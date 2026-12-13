#!/bin/sh
# Run the actual reader decision with fake transform attributes and allocator.
set -eu
reader=${1:?pass the path to dlls/mfreadwrite/reader.c}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/check" && rmdir "$tmp"' EXIT
{
cat <<'EOF'
#include <assert.h>
#include <stdlib.h>
typedef int BOOL, UINT32, IMFSample, HRESULT;
enum { FALSE, TRUE, MF_SOURCE_READERF_ERROR };
static const int MF_SA_D3D11_SHARED, MF_SA_D3D11_SHARED_WITHOUT_MUTEX = 1;
typedef struct { int flags[2], releases; } IMFAttributes;
struct transform_entry { IMFAttributes *transform; };
struct list { struct transform_entry *tail; };
struct media_stream { int index, allocator; struct list transforms; };
struct stream_response { int stream_index, status, stream_flags; IMFSample *sample; };
struct source_reader { struct media_stream *streams; struct stream_response *responses; };
static IMFSample original, copy;
static int allocations, releases;
#define SUCCEEDED(hr) ((hr) >= 0)
#define list_tail(list) ((list)->tail ? (list) : NULL)
#define LIST_ENTRY(ptr,type,field) ((ptr)->tail)
#define IMFTransform_GetOutputStreamAttributes(t,i,out) (assert((i)==0), *(out)=(t), (t) ? 0 : -1)
#define IMFAttributes_GetUINT32(a,k,v) (*(v)=(a)->flags[*(k)])
#define IMFAttributes_Release(a) (++(a)->releases)
#define LIST_FOR_EACH_ENTRY(r,list,type,field) for ((r)=*(list); (r); (r)=NULL)
#define IMFVideoSampleAllocatorEx_AllocateSample(a,s) (++allocations, *(s)=&copy, 0)
#define source_reader_copy_sample_buffer(a,b) assert((a)==&original && (b)==&copy)
#define IMFSample_Release(s) (++releases)
#define media_stream_detach_response(reader,r) (r)
EOF
sed -n '/^static BOOL media_stream_transform_output_is_shared(/,/^}/p
        /^static struct stream_response \*media_stream_pop_response(/,/^}/p' "$reader"
cat <<'EOF'
int main(void)
{
    IMFAttributes attrs = {0};
    struct transform_entry last = {&attrs};
    struct media_stream stream = {0, 1, {&last}};
    struct stream_response response = {0};
    struct source_reader reader = {&stream, &response};
    /* -1 means the attribute is absent. */
    for (int shared = -1; shared <= 1; ++shared)
        for (int without_mutex = -1; without_mutex <= 1; ++without_mutex)
        {
            int copied = shared != 1 && without_mutex != 1;
            attrs = (IMFAttributes){{shared, without_mutex}, 0};
            allocations = releases = 0;
            response.sample = &original;
            assert(media_stream_pop_response(&reader, NULL) == &response);
            assert(response.sample == (copied ? &copy : &original));
            assert(allocations == copied && releases == copied && attrs.releases == 1);
        }
    last.transform = NULL;
    assert(!media_stream_transform_output_is_shared(&stream));
    stream.transforms.tail = NULL;
    assert(!media_stream_transform_output_is_shared(&stream));
}
EOF
} | clang -Wall -Werror -x c - -o "$tmp/check"
"$tmp/check"
