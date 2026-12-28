/* Wine's H.264 decoder MFT must offer NV12 and decode a frame to it, in system memory
 * ("sys") or into textures from a D3D11 device manager ("d3d11").
 * Usage: test-h264-nv12.exe FILE.h264 WIDTH HEIGHT sys|d3d11 [force]
 * The stream is one solid frame of Y 91, U 180, V 93; "force" sets NV12 even when the
 * decoder does not list it. Prints PASS or FAIL lines; exits 0 only when all pass. */
#define COBJMACROS
#include <initguid.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>

DEFINE_GUID(CLSID_h264_decoder, 0x62ce7e72, 0x4c71, 0x4d20, 0xb1, 0x5d, 0x45, 0x28, 0x31, 0xa8, 0x7d, 0x9d);

static UINT32 width, height;
static BOOL force;

static int fail(const char *what, HRESULT hr)
{
    printf("FAIL: %s (hr %#lx)\n", what, hr);
    return 1;
}

/* Lists the output types and sets the first NV12 one; returns S_FALSE if NV12 was not listed. */
static HRESULT set_nv12(IMFTransform *transform)
{
    IMFMediaType *type, *nv12 = NULL;
    HRESULT hr;
    GUID subtype;
    DWORD i;

    printf("output types:");
    for (i = 0; SUCCEEDED(IMFTransform_GetOutputAvailableType(transform, 0, i, &type)); ++i)
    {
        IMFMediaType_GetGUID(type, &MF_MT_SUBTYPE, &subtype);
        printf(" %.4s", (char *)&subtype.Data1);
        if (!nv12 && IsEqualGUID(&subtype, &MFVideoFormat_NV12))
            nv12 = type;
        else
            IMFMediaType_Release(type);
    }
    printf("\n");
    if (nv12)
    {
        hr = IMFTransform_SetOutputType(transform, 0, nv12, 0);
        IMFMediaType_Release(nv12);
        return hr;
    }
    /* The decoder's first type with only the subtype changed: same size, stride and sample size. */
    if (!force || FAILED(hr = IMFTransform_GetOutputAvailableType(transform, 0, 0, &type)))
        return S_FALSE;
    MFCreateMediaType(&nv12);
    IMFMediaType_CopyAllItems(type, (IMFAttributes *)nv12);
    IMFMediaType_Release(type);
    IMFMediaType_SetGUID(nv12, &MF_MT_SUBTYPE, &MFVideoFormat_NV12);
    hr = IMFTransform_SetOutputType(transform, 0, nv12, 0);
    IMFMediaType_Release(nv12);
    return SUCCEEDED(hr) ? S_FALSE : hr;
}

static int check_frame(IMFTransform *transform, IMFSample *sample, BOOL d3d11)
{
    UINT32 w, h, plane_h, x, y, bad = 0;
    IMFMediaBuffer *buffer;
    IMFDXGIBuffer *dxgi;
    IMFMediaType *type;
    UINT64 frame_size;
    DWORD length;
    BYTE *data;
    HRESULT hr;

    IMFTransform_GetOutputCurrentType(transform, 0, &type);
    IMFMediaType_GetUINT64(type, &MF_MT_FRAME_SIZE, &frame_size);
    IMFMediaType_Release(type);
    w = frame_size >> 32;
    h = (UINT32)frame_size;
    if (FAILED(hr = IMFSample_GetBufferByIndex(sample, 0, &buffer)))
        return fail("no output buffer", hr);
    if (SUCCEEDED(IMFMediaBuffer_QueryInterface(buffer, &IID_IMFDXGIBuffer, (void **)&dxgi)))
    {
        D3D11_TEXTURE2D_DESC desc;
        ID3D11Texture2D *texture;
        if (FAILED(hr = IMFDXGIBuffer_GetResource(dxgi, &IID_ID3D11Texture2D, (void **)&texture)))
            return fail("DXGI buffer without a texture", hr);
        ID3D11Texture2D_GetDesc(texture, &desc);
        printf("texture %ux%u, DXGI format %u\n", desc.Width, desc.Height, desc.Format);
        if (desc.Format != DXGI_FORMAT_NV12)
            ++bad;
        ID3D11Texture2D_Release(texture);
        IMFDXGIBuffer_Release(dxgi);
    }
    else if (d3d11)
    {
        printf("FAIL: output is not a D3D11 texture\n");
        ++bad;
    }
    if (FAILED(hr = IMFMediaBuffer_Lock(buffer, &data, NULL, &length)))
        return fail("Lock", hr);
    /* The decoder may pad to whole macroblocks (640x368 for 640x360): check the picture only. */
    plane_h = length * 2 / (w * 3);
    printf("frame %ux%u, %lu bytes, plane height %u\n", w, h, length, plane_h);
    if (plane_h < h || w < width || h < height)
        bad = w * h;
    else
    {
        for (y = 0; y < height; ++y)
            for (x = 0; x < width; ++x)
                bad += abs(data[y * w + x] - 91) > 3;
        for (y = 0; y < height / 2; ++y)
            for (x = 0; x < width / 2; ++x)
            {
                const BYTE *uv = data + w * plane_h + y * w + 2 * x;
                bad += abs(uv[0] - 180) > 3 || abs(uv[1] - 93) > 3;
            }
        printf("first pixels: Y %u, U %u, V %u\n", data[0], data[w * plane_h], data[w * plane_h + 1]);
    }
    IMFMediaBuffer_Unlock(buffer);
    IMFMediaBuffer_Release(buffer);
    if (bad)
        printf("FAIL: %u samples differ from Y 91, U 180, V 93 in NV12 layout\n", bad);
    return !!bad;
}

int main(int argc, char **argv)
{
    IMFDXGIDeviceManager *manager = NULL;
    IMFMediaBuffer *buffer;
    IMFTransform *transform;
    IMFMediaType *type;
    IMFSample *sample;
    int failed = 0, frames = 0, i;
    BOOL d3d11, offered;
    BYTE *data;
    long size;
    HRESULT hr;
    FILE *file;

    if (argc < 5 || !(file = fopen(argv[1], "rb")))
    {
        printf("usage: %s FILE.h264 WIDTH HEIGHT sys|d3d11 [force]\n", argv[0]);
        return 2;
    }
    width = atoi(argv[2]);
    height = atoi(argv[3]);
    d3d11 = !strcmp(argv[4], "d3d11");
    force = argc > 5 && !strcmp(argv[5], "force");
    fseek(file, 0, SEEK_END);
    size = ftell(file);
    fseek(file, 0, SEEK_SET);

    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION, MFSTARTUP_FULL);
    if (FAILED(hr = CoCreateInstance(&CLSID_h264_decoder, NULL, CLSCTX_INPROC_SERVER, &IID_IMFTransform,
            (void **)&transform)))
        return fail("create the H.264 decoder", hr);

    if (d3d11)
    {
        ID3D11Device *device;
        UINT token;
        if (FAILED(hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                NULL, 0, D3D11_SDK_VERSION, &device, NULL, NULL)))
            return fail("D3D11CreateDevice", hr);
        if (FAILED(hr = MFCreateDXGIDeviceManager(&token, &manager))
                || FAILED(hr = IMFDXGIDeviceManager_ResetDevice(manager, (IUnknown *)device, token)))
            return fail("DXGI device manager", hr);
        if (FAILED(hr = IMFTransform_ProcessMessage(transform, MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)manager)))
            return fail("MFT_MESSAGE_SET_D3D_MANAGER", hr);
        ID3D11Device_Release(device);
    }

    MFCreateMediaType(&type);
    IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, &MFVideoFormat_H264);
    IMFMediaType_SetUINT64(type, &MF_MT_FRAME_SIZE, (UINT64)width << 32 | height);
    if (FAILED(hr = IMFTransform_SetInputType(transform, 0, type, 0)))
        return fail("SetInputType H264", hr);
    IMFMediaType_Release(type);

    if (FAILED(hr = set_nv12(transform)))
        return fail("SetOutputType NV12", hr);
    offered = hr == S_OK;
    printf("%s: NV12 %s\n", offered ? "PASS" : "FAIL", offered ? "offered" : "not offered");
    if (!offered && !force)
        return 1;
    failed |= !offered;

    MFCreateMemoryBuffer(size, &buffer);
    IMFMediaBuffer_Lock(buffer, &data, NULL, NULL);
    if (fread(data, 1, size, file) != (size_t)size)
        return fail("read the stream", E_FAIL);
    IMFMediaBuffer_Unlock(buffer);
    IMFMediaBuffer_SetCurrentLength(buffer, size);
    MFCreateSample(&sample);
    IMFSample_AddBuffer(sample, buffer);
    IMFSample_SetSampleTime(sample, 0);
    IMFSample_SetSampleDuration(sample, 333333);
    IMFTransform_ProcessMessage(transform, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    IMFTransform_ProcessMessage(transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    if (FAILED(hr = IMFTransform_ProcessInput(transform, 0, sample, 0)))
        return fail("ProcessInput", hr);
    IMFSample_Release(sample);
    IMFMediaBuffer_Release(buffer);
    IMFTransform_ProcessMessage(transform, MFT_MESSAGE_COMMAND_DRAIN, 0);

    for (i = 0; i < 8; ++i)
    {
        MFT_OUTPUT_STREAM_INFO info;
        MFT_OUTPUT_DATA_BUFFER out = {0};
        DWORD status;

        IMFTransform_GetOutputStreamInfo(transform, 0, &info);
        if (!(info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES))
        {
            MFCreateMemoryBuffer(info.cbSize, &buffer);
            MFCreateSample(&out.pSample);
            IMFSample_AddBuffer(out.pSample, buffer);
            IMFMediaBuffer_Release(buffer);
        }
        hr = IMFTransform_ProcessOutput(transform, 0, 1, &out, &status);
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE)
        {
            if (FAILED(hr = set_nv12(transform)))
                return fail("SetOutputType NV12 after the stream change", hr);
            if (hr == S_FALSE)
                failed = 1;
        }
        else if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
            i = 8;
        else if (FAILED(hr))
            return fail("ProcessOutput", hr);
        else
        {
            failed |= check_frame(transform, out.pSample, d3d11);
            ++frames;
        }
        if (out.pSample)
            IMFSample_Release(out.pSample);
        if (out.pEvents)
            IMFCollection_Release(out.pEvents);
    }
    if (!frames)
        failed = fail("no frame decoded", hr);
    else if (!failed)
        printf("PASS: %d NV12 frame(s) of %ux%u decoded (%s)\n", frames, width, height, argv[4]);

    IMFTransform_Release(transform);
    if (manager)
        IMFDXGIDeviceManager_Release(manager);
    MFShutdown();
    CoUninitialize();
    return failed;
}
