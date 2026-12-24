@echo off
rem Start the bundled Handsfree brain on ws://127.0.0.1:8865 (loopback only).
rem Then, in another terminal: handsfree-windows --text "..." [--private APP]
rem -I: isolated, so user site-packages, PYTHONPATH and PYTHONUSERBASE cannot load code into the brain.
"%~dp0brain\python\python.exe" -I -B -m handsfree.cli serve %*
