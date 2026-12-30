Code.require_file("support/unix_socket_server.exs", __DIR__)
ExUnit.start()
Mox.defmock(ExSecrets.GoogleHTTPMock, for: ExSecrets.HTTPAdapterBehavior)
