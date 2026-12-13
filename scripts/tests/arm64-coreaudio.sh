#!/bin/sh
# sh scripts/tests/arm64-coreaudio.sh PATCHED_WINE_SOURCE CONFIGURED_WINE_BUILD
set -eu
skip() { echo "arm64-coreaudio: skipped ($1)"; exit 0; }
[ "$#" -eq 2 ] || skip "need patched Wine source and configured build"
[ "$(uname -s)" = Darwin ] || skip "requires macOS"
command -v clang >/dev/null || skip "missing clang"
src=$1/dlls/winecoreaudio.drv/coreaudio.c
for file in "$src" "$1/include/windef.h" "$2/include/config.h" "$2/include/mmdeviceapi.h" "$2/include/audioclient.h"; do
    [ -f "$file" ] || skip "missing $file"
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    sed '/^static AudioDeviceID get_default_render_device(/,$d' "$src"
    cat <<'EOF'
#include <assert.h>
#define capture_resample(s) abort()
static int reads, switch_after, starts, failures, buffers, disposed, stops, reject, requests;
#define get_default_render_device() (++reads > switch_after ? 2 : 1)
#define dev_id_from_device(...) 1
#define device_has_channels(...) TRUE
#define get_device_period_frame_range(d,f,l,h) (*(l)=64, *(h)=512, S_OK)
static HRESULT request_frames(AudioDeviceID device, unsigned int frames)
{
    assert(frames==240);
    if(device==1) return S_OK;
    ++requests;
    return reject ? E_FAIL : S_OK;
}
#define set_device_period_frame_size(d,f,n) request_frames(d,n)
#define AudioObjectSetPropertyData(...) (abort(), noErr)
#define get_audiounit(f,d) ((AudioUnit)(uintptr_t)(d))
#define ca_setup_audiounit(d,f,s,u,fmt,desc,m,c) (*(m)=(AudioUnit)(uintptr_t)((d)+2), *(desc)=(AudioStreamBasicDescription){0}, S_OK)
#define AudioUnitSetProperty(...) noErr
#define AudioUnitInitialize(...) noErr
#define AudioOutputUnitStop(u) (assert(u), ++stops, noErr)
#define AudioOutputUnitStart(u) (++starts == 1 || starts > failures + 1 ? noErr : -1)
static void dispose(uintptr_t id)
{
    assert(id && id <= 4 && !(disposed & (1 << id)));
    disposed |= 1 << id;
}
#define AudioComponentInstanceDispose(u) dispose((uintptr_t)(u))
#define NtAllocateVirtualMemory(p,b,z,s,t,a) (++buffers, *(b)=malloc(*(s)), 0)
#define NtFreeVirtualMemory(p,b,s,t) (--buffers, free(*(b)))
#undef WARN
#undef TRACE
#define WARN(...)
#define TRACE(...)
EOF
    sed -n '/^static void move_stream_to_device(/,/^static NTSTATUS unix_get_mix_format(/{ /^static NTSTATUS unix_get_mix_format(/!p; }
            /^static UINT32 get_current_padding_nolock(/,/^static void unix_timer_loop(/{ /^static void unix_timer_loop(/!p; }
            /^static NTSTATUS unix_set_volumes(/,/^}/p' "$src"
    cat <<'EOF'
static void test_moves(void)
{
    WAVEFORMATEX fmt = {.wFormatTag=WAVE_FORMAT_PCM, .wBitsPerSample=16, .nSamplesPerSec=48000, .nChannels=2, .nBlockAlign=4};
    default_follow_queue = dispatch_get_main_queue();
    for(switch_after=1; switch_after<=2; ++switch_after){
        for(failures=0; failures<=2; ++failures){
            stream_handle handle = 0;
            UINT32 channels = 0, padding;
            struct create_stream_params create = {.flow=eRender, .share=AUDCLNT_SHAREMODE_SHARED,
                .duration=200000, .period=100000, .fmt=&fmt, .stream=&handle, .channel_count=&channels};
            reads = starts = disposed = requests = 0;
            unix_create_stream(&create);
            if(switch_after==1 && failures==2){
                assert(create.result==AUDCLNT_E_DEVICE_INVALIDATED && !handle && !channels);
            }else{
                assert(create.result==S_OK && handle && channels==2);
                struct coreaudio_stream *stream = handle_get_stream(handle);
                struct get_current_padding_params get = {.stream=handle, .padding=&padding};
                struct release_stream_params release = {.stream=handle};
                if(switch_after==2){
                    float volumes[] = {1, .5f}, session[] = {.25f, 1};
                    struct set_volumes_params set = {.stream=handle, .master_volume=.5f,
                        .volumes=volumes, .session_volumes=session};
                    unix_set_volumes(&set);
                    volumes[1] = session[0] = 1;
                    stream->playing = TRUE;
                    stops = 0;
                    default_render_device_changed();
                    assert(stops==(failures ? 2 : 1) && stream->playing==(failures<2));
                    if(failures<2){
                        struct { UInt32 count; AudioBuffer buffers[2]; } data = {.count=2};
                        float left, right;
                        INT16 samples[] = {16384, -16384};
                        data.buffers[0].mData = &left;
                        data.buffers[1].mData = &right;
                        memcpy(stream->local_buffer, samples, sizeof(samples));
                        stream->held_frames = 1;
                        ca_render_cb(stream, NULL, NULL, 0, 1, (AudioBufferList *)&data);
                        assert(left==.0625f && right==-.125f);
                        stream->mixer_unit = NULL;
                        data.buffers[0].mData = samples;
                        stream->lcl_offs_frames = 0;
                        stream->held_frames = 1;
                        ca_render_cb(stream, NULL, NULL, 0, 1, (AudioBufferList *)&data);
                        assert(samples[0]==2048 && samples[1]==-4096);
                        float input[] = {.75f, -.5f}, output[2];
                        stream->fmt->wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
                        stream->fmt->wBitsPerSample = 32;
                        stream->fmt->nBlockAlign = sizeof(input);
                        data.buffers[0].mData = output;
                        memcpy(stream->local_buffer, input, sizeof(input));
                        for(int i=0; i<=2; ++i){
                            set.master_volume = i * .5f;
                            unix_set_volumes(&set);
                            stream->lcl_offs_frames = 0;
                            stream->held_frames = 1;
                            ca_render_cb(stream, NULL, NULL, 0, 1, (AudioBufferList *)&data);
                            assert(output[0]==input[0]*set.master_volume && output[1]==input[1]*set.master_volume);
                        }
                        stream->mixer_unit = (AudioUnit)(uintptr_t)(stream->dev_id+2);
                    }
                }
                unix_get_current_padding(&get);
                if(failures==2){
                    assert(!stream->unit && !stream->playing && get.result==AUDCLNT_E_DEVICE_INVALIDATED);
                    default_render_device_changed();
                }else{
                    assert(get.result==S_OK && stream->dev_id==(failures ? 1 : 2));
                    assert((uintptr_t)stream->unit==stream->dev_id && (uintptr_t)stream->mixer_unit==stream->dev_id+2);
                }
                unix_release_stream(&release);
            }
            assert(requests==1 && starts==(failures ? 3 : 2) && disposed==30 && !buffers && list_empty(&default_follow_streams));
        }
    }
}
int main(void)
{
    for(reject=0; reject<=1; ++reject) test_moves();
}
EOF
} > "$tmp/test.c"
clang -std=gnu23 -O2 -fvisibility=hidden -Wl,-dead_strip -Wl,-undefined,dynamic_lookup \
    -I"$1/dlls/winecoreaudio.drv" -I"$2/include" -I"$1/include" -D__WINESRC__ -DWINE_UNIX_LIB \
    "$tmp/test.c" -o "$tmp/test"
"$tmp/test"
