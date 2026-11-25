"""Ephemeral localhost (127.0.0.1:0) mock servers for FreeFuse E2E tests."""

from .ecosystem_servers import (
    MockAListServer,
    MockBangumiServer,
    MockCloudDriveServer,
    MockHTTPConnectProxy,
    MockOnlineSubtitleServer,
    MockSOCKS5Proxy,
    MockWebhookServer,
)
from .http_streaming import (
    AUTH_LEAK_HEADERS,
    MockMultiCDNHLSServer,
    MockOriginRedirectServer,
    MockRemoteISOServer,
    MockStreamingRangeServer,
)
from .media_servers import MockEmbyJellyfinServer, MockPlexServer
from .sftp_server import MockSFTPServer, MockSSHAuthRejectStub

__all__ = [
    "AUTH_LEAK_HEADERS",
    "MockOriginRedirectServer",
    "MockStreamingRangeServer",
    "MockMultiCDNHLSServer",
    "MockRemoteISOServer",
    "MockEmbyJellyfinServer",
    "MockPlexServer",
    "MockAListServer",
    "MockHTTPConnectProxy",
    "MockSOCKS5Proxy",
    "MockOnlineSubtitleServer",
    "MockBangumiServer",
    "MockCloudDriveServer",
    "MockWebhookServer",
    "MockSFTPServer",
    "MockSSHAuthRejectStub",
]
