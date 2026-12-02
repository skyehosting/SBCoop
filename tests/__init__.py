"""The project's tests (python -m unittest discover -s tests -t .).

A run normally takes about 2-3 minutes. If one is still going after HANG_DUMP_S, every thread's Python stack is written
to stderr once (it keeps running), so a run that hangs and is stopped at the verify's 600 s limit says where it was
stuck (fix ledger F-20261201-0019: a run stalled once before NativeClientTest's first test and did not repeat)."""
import faulthandler
import sys

HANG_DUMP_S = 500

faulthandler.dump_traceback_later(HANG_DUMP_S, repeat=False, file=sys.stderr, exit=False)
