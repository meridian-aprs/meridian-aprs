/// The raw connection under `AprsIsTransport`, which differs in the browser.
library;

export 'aprs_is_socket_io.dart'
    if (dart.library.js_interop) 'aprs_is_socket_web.dart'
    show openAprsIsSocket;

abstract interface class AprsIsSocket {
  /// Ends, with or without an error, when the connection does.
  Stream<List<int>> get input;

  /// Does nothing if the connection is gone; [input] reports that.
  void write(String text);

  Future<void> close();

  /// Closes at once, without waiting for anything still being sent.
  void destroy();
}
