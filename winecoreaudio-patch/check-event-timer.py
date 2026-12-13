"""Check the patched WineCX driver without starting Wine or opening an audio device."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

src = Path(sys.argv[1]).read_text()
functions = "\n".join(re.search(r"static NTSTATUS unix_"+name+r"\(void \*args\).*?\n}",src,re.S)[0] for name in ["start","stop","set_event_handle"])
test = """
#include <assert.h>
typedef int NTSTATUS, HRESULT, WCHAR;
enum { STATUS_SUCCESS, S_FALSE, AUDCLNT_E_EVENTHANDLE_NOT_SET, AUDCLNT_E_NOT_STOPPED,
       AUDCLNT_E_DEVICE_INVALIDATED, AUDCLNT_E_EVENTHANDLE_NOT_EXPECTED, ERROR_INVALID_NAME };
#define TRUE 1
#define FALSE 0
#define S_OK 0
#define AUDCLNT_STREAMFLAGS_EVENTCALLBACK 4
#define HRESULT_FROM_WIN32(x) (x)
#define handle_get_stream(x) (x)
#define os_unfair_lock_lock(x) assert(!(*(x))++)
#define os_unfair_lock_unlock(x) assert((*(x))-- == 1)
static int created;
#define create_unix_thread(h,n,f,s) do {assert(!(s)->lock); *(h)=++created;} while(0)
struct coreaudio_stream {int flags,event,playing,timer_thread,lock,unit;};
struct start_params {struct coreaudio_stream *stream; int result,event;};
#define stop_params start_params
#define set_event_handle_params start_params
""" + functions + """
int main(void) {
    struct coreaudio_stream s = {.flags=2,.unit=1};
    struct start_params p = {&s,0,7};
    unix_set_event_handle(&p); assert(p.result==AUDCLNT_E_EVENTHANDLE_NOT_EXPECTED);
    unix_start(&p); assert(!p.result && s.playing && !created);
    unix_start(&p); assert(p.result==AUDCLNT_E_NOT_STOPPED && !created);
    unix_stop(&p); assert(!p.result && !s.playing);
    unix_start(&p); assert(!p.result && !created);
    s=(struct coreaudio_stream){.flags=6,.unit=1};
    unix_start(&p); assert(p.result==AUDCLNT_E_EVENTHANDLE_NOT_SET && !s.playing && !created);
    unix_set_event_handle(&p); assert(!p.result && s.event==7 && !created);
    unix_start(&p); assert(!p.result && s.playing && created==1);
    unix_start(&p); assert(p.result==AUDCLNT_E_NOT_STOPPED && created==1);
    unix_stop(&p); assert(!p.result && !s.playing && s.timer_thread);
    unix_stop(&p); assert(p.result==S_FALSE);
    unix_start(&p); assert(!p.result && s.playing && created==1 && !s.lock);
}
"""

with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / "check"
    subprocess.run(["clang", "-x", "c", "-", "-o", exe], input=test, text=True, check=True)
    subprocess.run([exe], check=True)
