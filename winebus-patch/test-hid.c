/* Exercise Wine's process_hid_report with a one-report queue and a padded cache. */
#include <assert.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned char BYTE;
typedef unsigned int DWORD, ULONG, IRP;
struct hid_report { int entry; ULONG length; BYTE buffer[32]; };
struct device_extension {
    int state, report_fixups;
    struct { struct { BYTE ReportID; } ReportIDs[1]; } collection_desc;
    struct hid_report *last_reports[256];
};
typedef struct { struct device_extension *DeviceExtension; } DEVICE_OBJECT;
static struct hid_report *queued;
static int locked, fail_alloc;
#define DEVICE_STATE_STARTED 1
#define HIDRAW_FIXUP_DUALSHOCK_BT 1
#define HIDRAW_FIXUP_DUALSENSE_BT 2
#define TRACE(...)
#define WARN(...)
#define RtlEnterCriticalSection(cs) do { assert(!locked); locked = 1; } while (0)
#define RtlLeaveCriticalSection(cs) do { assert(locked); locked = 0; } while (0)
#define RtlAllocateHeap(heap, flags, size) (fail_alloc ? NULL : malloc(size))
#define list_add_tail(list, node) (queued = (struct hid_report *)(node))
#define pop_pending_read(ext) NULL
#define deliver_next_report(ext, irp) abort()
#define IoCompleteRequest(irp, increment) abort()

#include "process_hid_report.inc"

int main(void)
{
    struct hid_report cache = {.length = 12};
    struct device_extension ext = {.state = DEVICE_STATE_STARTED};
    DEVICE_OBJECT device = {&ext};
    BYTE data[16] = {0x11,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15};
    ext.last_reports[0] = &cache;
    for (unsigned n = 8; n <= 16; n += 4)
    {
        unsigned len = n > 12 ? 12 : n;
        memset(cache.buffer, 0xff, sizeof(cache.buffer));
        process_hid_report(&device, data, n);
        assert(!locked && queued && queued->length == len && !memcmp(queued->buffer, data, len));
        assert(!memcmp(cache.buffer, data, len) && cache.buffer[len] == 0xff);
        free(queued);
        queued = NULL;
    }
    ext.collection_desc.ReportIDs[0].ReportID = 1;
    process_hid_report(&device, data, 16);
    assert(!locked && !queued);
    ext.last_reports[0x11] = &cache;
    fail_alloc = 1;
    process_hid_report(&device, data, 16);
    assert(!locked && !queued);
    fail_alloc = 0;
    ext.state = 0;
    process_hid_report(&device, data, 16);
    assert(!locked && !queued);
    ext.state = DEVICE_STATE_STARTED;
    ext.report_fixups = HIDRAW_FIXUP_DUALSHOCK_BT;
    process_hid_report(&device, data, 16);
    assert(!locked && queued && queued->length == 10 && queued->buffer[0] == 1);
    assert(!memcmp(queued->buffer + 1, data + 3, 9));
    free(queued);
    queued = NULL;
    data[0] = 0x31;
    ext.last_reports[0x31] = &cache;
    ext.report_fixups = HIDRAW_FIXUP_DUALSENSE_BT;
    process_hid_report(&device, data, 16);
    BYTE expected[] = {1,2,3,4,5,9,10,11,6,7};
    assert(!locked && queued && queued->length == sizeof(expected));
    assert(!memcmp(queued->buffer, expected, sizeof(expected)));
    free(queued);
}
