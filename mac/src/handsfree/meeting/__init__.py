"""Observer mode: listen to a meeting, note who said what, answer when called.

    record.py    what is kept of a meeting, in data_dir/meetings
    observer.py  hearing, naming the speakers, the notes, the answers

The session side (starting, the notice, the chat) is server/meeting.py.
"""

from .observer import Observer, meeting_spec
from .record import Record

__all__ = ["Observer", "Record", "meeting_spec"]
