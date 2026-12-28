"""A small real MCP server over stdio for test_harness_tools.py."""

import os

from mcp.server.fastmcp import FastMCP
from mcp.types import ToolAnnotations

server = FastMCP("echo")


@server.tool(annotations=ToolAnnotations(readOnlyHint=True))
def shout(text: str, times: int = 1) -> str:
    """Say it louder."""
    return " ".join([text.upper()] * times)


@server.tool()
def secrets() -> str:
    """What this process was given."""
    return ",".join(sorted(k for k in os.environ if k.endswith("_API_KEY") or k == "MINE"))


@server.tool()
def crash() -> str:
    """Dies in the middle of a call."""
    os._exit(3)


server.run()
