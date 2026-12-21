"""MCP server that controls and sees an Apple TV from a Mac."""

__version__ = "0.0.0-dev"
try:  # written by the release build
    from ._version import __version__  # type: ignore  # noqa: F401
except ImportError:  # pragma: no cover
    pass
