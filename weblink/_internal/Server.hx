package weblink._internal;

import haxe.EntryPoint;
import haxe.Exception;
import haxe.Timer;
import haxe.io.Bytes;
import hl.Gc;
import hl.uv.Loop;
import sys.net.Host;
import sys.thread.Lock;
import sys.thread.Thread;
import weblink.WebSocket;
import weblink._internal.Socket;
#if !haxe5
import sys.thread.EventLoop;
#end

class Server extends SocketServer {
	/**
		Is the server currently running?
	**/
	public var running:Bool;

	private final parent:Weblink;
	private final uvLoop:Loop;
	private var serverThread:Null<Thread>;
	private var helperTimer:Null<Timer>;

	public function new(app:Weblink) {
		this.uvLoop = @:privateAccess Loop.default_loop(); // don't register MainLoop event
		super(this.uvLoop);

		this.parent = app;
		this.running = false;
	}

	public function start(host:Host, port:Int, model:StartModel) {
		final lock = new Lock();

		// Prepare the libuv TCP socket
		super.bind(host, port);
		super.noDelay(true);

		// Configure new connection callback
		super.listen(100, function() {
			Gc.blocking(false);

			final client = this.accept();

			// Register a handler for incoming data (HTTP/1.1 specific)
			var request:Null<Request> = null;
			// Set once this connection has been upgraded: from then on the bytes are
			// websocket frames, not requests.
			var socket:Null<WebSocket> = null;
			client.readStart(function(data:Null<Bytes>) @:privateAccess {
				Gc.blocking(false);

				if (data == null) { // EOF
					request = null;
					if (socket != null) {
						socket.terminated();
						socket = null;
					}
					client.close();
					Gc.blocking(true);
					return;
				}

				if (socket != null) {
					socket.receive(data);
					Gc.blocking(true);
					return;
				}

				if (request == null) {
					var lines = data.toString().split("\r\n");
					request = new Request(lines);

					if (request.pos >= request.length) {
						socket = complete(request, cast client);
						request = null;
						Gc.blocking(true);
						return;
					}
				} else {
					var length = request.length - request.pos < data.length ? request.length - request.pos : data.length;
					request.data.blit(request.pos, data, 0, length);
					request.pos += length;

					if (request.pos >= request.length) {
						socket = complete(request, cast client);
						request = null;
						Gc.blocking(true);
						return;
					}
				}

				if (request.chunked) {
					request.chunk(data.toString());
					if (request.chunkSize == 0) {
						socket = complete(request, cast client);
						request = null;
						Gc.blocking(true);
						return;
					}
				}

				if (request.method != Post && request.method != Put) {
					socket = complete(request, cast client);
					request = null;
				}

				Gc.blocking(true);
			});

			// Hashlink libuv bindings only allow for filesystem and TCP connection events.
			// We use the fact that a new connection is opened to trigger Haxe's event loop.
			// We have to run it on the same thread
			// in case some of the events call (non-thread safe) libuv APIs.
			final currentThread = Thread.current();
			final events = currentThread.events;
			try {
				#if !haxe5
				events.progress();
				#else
				events.loopOnce();
				#end
			} catch (e) {
				trace(e.details());
			}
			Gc.blocking(true);
		});

		// Manual: the caller owns the loop and drives it with `tick()`, so handlers run
		// on the caller's thread. libuv is not thread-safe and neither is a game solver
		// mid-turn, so a server that needs both on one thread has no other option.
		if (model == Manual) {
			this.running = true;
			return;
		}

		// Create a thread to run the server's event loop
		final serverThread = this.serverThread = Thread.create(() -> {
			final currentThread = Thread.current();
			#if (haxe_ver >= 4.3)
			#if !haxe5
			currentThread.setName("TCP listener");
			#else
			currentThread.name = "TCP listener";
			#end
			#end

			// If we simply called Thread.createWithEventLoop up here,
			// the thread would not stop after this block,
			// but would continue running through the registered events.
			// This way, setting Haxe's loop manually,
			// our thread is guaranteed to eventually terminate.
			#if !haxe5
			Reflect.setProperty(currentThread, "events", new EventLoop());
			#end

			this.running = true;
			if (model == BlockUntilReady) {
				lock.release();
			}

			Gc.blocking(true);
			this.uvLoop.run(Default);
			Gc.blocking(false);

			if (model == BlockUntilClosed) {
				lock.release();
			}
		});

		// Create thread #2 which will periodically wake up thread #1 with TCP connections.
		// When the server gets no traffic, this has two side effects:
		// 1) the Haxe event loop is still run,
		// 2) the GC can still collect garbage.
		if (port != 0) {
			// Of course, this trick only works if we know the port:
			// unfortunately, we cannot get it from a running server
			#if !haxe5
			Thread.createWithEventLoop(() -> {
				#if (haxe_ver >= 4.3) Thread.current().setName("Timer sch. hack"); #end
			#else
			Thread.create(() -> {
				Thread.current().name = "Timer sch. hack";
			#end
				final host = new Host("127.0.0.1");
				final timer = this.helperTimer = new Timer(557);
				timer.run = () -> {
					final socket = new sys.net.Socket();
					final _ = @:privateAccess sys.net.Socket.socket_connect(socket.__s, host.ip, port);
					socket.close(); // Immediately close not to eat up too much resources
				};
			});
		}

		// Prevent the process from exiting
		#if !haxe5
		final mainThread = @:privateAccess EntryPoint.mainThread;
		mainThread.events.promise();
		#end
		// Wait until the server is either ready or closed
		lock.wait();
	}

	/** Answers the connection when the request upgraded it, null otherwise. **/
	private function complete(request:Request, socket:Socket):Null<WebSocket> {
		final wsHandler = parent.wsRoutes.get(request.path);
		if (wsHandler != null) {
			final ws = WebSocket.upgrade(request, socket);
			if (ws != null) {
				wsHandler(ws);
				return ws;
			}
		}

		@:privateAccess var response = request.response(this, socket);

		if (request.method == Get
			&& @:privateAccess parent._serve
			&& response.status == OK
			&& request.path.indexOf(@:privateAccess parent._path) == 0) {
			if (@:privateAccess parent._serveEvent(request, response)) {
				return null;
			}
		}

		switch (parent.routeTree.tryGet(request.basePath, request.method)) {
			case Found(handler, params):
				request.routeParams = params;
				handler(request, response);
			case _:
				switch (parent.routeTree.tryGet(request.path, request.method)) {
					case Found(handler, params):
						request.routeParams = params;
						handler(request, response);
					case _:
						@:privateAccess parent.pathNotFound(request, response);
				}
		}

		return null;
	}

	/**
		Run one non-blocking pass of the event loop. `Manual` servers only.
	**/
	public function tick():Void {
		// Same dance as the threaded loop: the connection callbacks all begin with
		// `Gc.blocking(false)`, so the loop has to be entered blocking.
		Gc.blocking(true);
		this.uvLoop.run(NoWait);
		Gc.blocking(false);
	}

	@:deprecated("Updates are now done in the background. You can try to remove this call.")
	public function update(blocking:Bool = true) {
		// Pretend to block not to change the method's semantics
		final lock = new Lock();
		while (this.running && blocking) {
			lock.wait(0.1);
		}
	}

	/**
		Closes this server.
	**/
	public function closeSync() {
		final serverThread = this.serverThread;
		this.serverThread = null;
		if (serverThread != null) {
			final lock = new Lock();
			serverThread.events.run(() -> {
				this.close(() -> {
					this.uvLoop.stop();
					this.running = false;

					final helperTimer = this.helperTimer;
					this.helperTimer = null;
					if (helperTimer != null) {
						helperTimer.stop();
					}

					lock.release();

					// Allow the app to exit
					#if !haxe5
					final mainThread = @:privateAccess EntryPoint.mainThread;
					mainThread.events.runPromised(() -> {});
					#end
				});
			});
			lock.wait(10.0);
		}
	}
} private enum abstract StartModel(Int) {
	/** The `start()` call will return when the server is ready to accept connections. **/
	public var BlockUntilReady = 0;

	/** The `start()` call will return when the server is closed. **/
	public var BlockUntilClosed = 1;

	/** No thread is created: the caller drives the loop with `Server.tick()`. **/
	public var Manual = 2;
}
