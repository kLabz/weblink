package weblink;

import haxe.crypto.Base64;
import haxe.crypto.Sha1;
import haxe.io.Bytes;
import weblink._internal.Socket;

/**
	A live RFC 6455 connection, handed to the handler registered with `Weblink.ws`.

	The same libuv stream the HTTP parser was reading: after the 101 the connection
	stops being request/response for good, so there is no `Response` here.
**/
class WebSocket {
	static inline var GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

	// A frame is buffered whole before it is delivered, so this bounds what one
	// connection can make the server allocate.
	static inline var MAX_MESSAGE = 1 << 20;

	static inline var CONTINUATION = 0x0;
	static inline var TEXT = 0x1;
	static inline var BINARY = 0x2;
	static inline var CLOSE = 0x8;
	static inline var PING = 0x9;
	static inline var PONG = 0xA;

	public var onMessage:Null<(data:Bytes, text:Bool) -> Void>;
	public var onClose:Null<Void->Void>;
	public var closed(default, null):Bool = false;

	/** The request that upgraded, for route params, headers and query. **/
	public final request:Request;

	final socket:Socket;

	var buffer:Bytes;
	var bufferLen:Int = 0;
	var fragmentOpcode:Int = -1;
	var fragments:Null<Bytes> = null;

	function new(socket:Socket, request:Request) {
		this.socket = socket;
		this.request = request;
		this.buffer = Bytes.alloc(1024);
	}

	public function send(data:Bytes):Void {
		writeFrame(BINARY, data);
	}

	public function sendString(text:String):Void {
		writeFrame(TEXT, Bytes.ofString(text, UTF8));
	}

	public function close():Void {
		if (closed) return;
		writeFrame(CLOSE, Bytes.alloc(0));
		shutdown();
	}

	static function acceptKey(key:String):String {
		return Base64.encode(Sha1.make(Bytes.ofString(key + GUID)));
	}

	/** Answers null when the request is not a well-formed upgrade. **/
	@:allow(weblink._internal.Server)
	static function upgrade(request:Request, socket:Socket):Null<WebSocket> {
		var upgrade = request.headers.get("upgrade");
		if (upgrade == null || upgrade.toLowerCase() != "websocket") return null;

		var key = request.headers.get("sec-websocket-key");
		if (key == null) return null;

		var head = new StringBuf();
		head.add("HTTP/1.1 101 Switching Protocols\r\n");
		head.add("Upgrade: websocket\r\n");
		head.add("Connection: Upgrade\r\n");
		head.add('Sec-WebSocket-Accept: ${acceptKey(key)}\r\n\r\n');
		socket.writeString(head.toString());

		return new WebSocket(socket, request);
	}

	@:allow(weblink._internal.Server)
	function receive(data:Bytes):Void {
		if (closed) return;

		if (bufferLen + data.length > buffer.length) {
			var size = buffer.length;
			while (size < bufferLen + data.length) size *= 2;
			var grown = Bytes.alloc(size);
			grown.blit(0, buffer, 0, bufferLen);
			buffer = grown;
		}

		buffer.blit(bufferLen, data, 0, data.length);
		bufferLen += data.length;
		parse();
	}

	@:allow(weblink._internal.Server)
	function terminated():Void {
		shutdown();
	}

	function shutdown():Void {
		if (closed) return;
		closed = true;
		try socket.close() catch (_) {}
		if (onClose != null) onClose();
	}

	function parse():Void {
		while (!closed) {
			if (bufferLen < 2) return;

			var b0 = buffer.get(0);
			var b1 = buffer.get(1);
			var fin = (b0 & 0x80) != 0;
			var opcode = b0 & 0x0F;
			var masked = (b1 & 0x80) != 0;
			var length = b1 & 0x7F;
			var pos = 2;

			if (length == 126) {
				if (bufferLen < 4) return;
				length = (buffer.get(2) << 8) | buffer.get(3);
				pos = 4;
			} else if (length == 127) {
				if (bufferLen < 10) return;
				// Anything with a high word set is past MAX_MESSAGE by definition.
				for (i in 2...6) if (buffer.get(i) != 0) return fail();
				length = (buffer.get(6) << 24) | (buffer.get(7) << 16) | (buffer.get(8) << 8) | buffer.get(9);
				pos = 10;
			}

			if (length < 0 || length > MAX_MESSAGE) return fail();

			var mask = pos;
			if (masked) {
				if (bufferLen < pos + 4) return;
				pos += 4;
			}

			if (bufferLen < pos + length) return;

			var payload = buffer.sub(pos, length);
			if (masked) {
				for (i in 0...length) payload.set(i, payload.get(i) ^ buffer.get(mask + (i & 3)));
			}

			consume(pos + length);
			handle(fin, opcode, payload);
		}
	}

	function handle(fin:Bool, opcode:Int, payload:Bytes):Void {
		switch (opcode) {
			case PING:
				writeFrame(PONG, payload);

			case PONG:

			case CLOSE:
				if (!closed) {
					writeFrame(CLOSE, Bytes.alloc(0));
					shutdown();
				}

			case CONTINUATION:
				if (fragmentOpcode < 0) return fail();
				append(payload);
				if (fin) {
					var data = fragments;
					var text = fragmentOpcode == TEXT;
					fragments = null;
					fragmentOpcode = -1;
					deliver(data, text);
				}

			case TEXT | BINARY:
				if (fin) {
					deliver(payload, opcode == TEXT);
				} else {
					fragmentOpcode = opcode;
					fragments = payload;
				}

			case _:
				fail();
		}
	}

	function append(payload:Bytes):Void {
		if (fragments.length + payload.length > MAX_MESSAGE) return fail();
		var grown = Bytes.alloc(fragments.length + payload.length);
		grown.blit(0, fragments, 0, fragments.length);
		grown.blit(fragments.length, payload, 0, payload.length);
		fragments = grown;
	}

	inline function deliver(data:Bytes, text:Bool):Void {
		if (onMessage != null) onMessage(data, text);
	}

	function consume(count:Int):Void {
		bufferLen -= count;
		if (bufferLen > 0) buffer.blit(0, buffer, count, bufferLen);
	}

	/** Protocol violations are not negotiated: drop the connection. **/
	function fail():Void {
		bufferLen = 0;
		shutdown();
	}

	function writeFrame(opcode:Int, payload:Bytes):Void {
		if (closed) return;

		var length = payload.length;
		var header = length < 126 ? 2 : (length < 65536 ? 4 : 10);
		var frame = Bytes.alloc(header + length);

		frame.set(0, 0x80 | opcode);
		if (length < 126) {
			frame.set(1, length);
		} else if (length < 65536) {
			frame.set(1, 126);
			frame.set(2, length >> 8);
			frame.set(3, length & 0xFF);
		} else {
			frame.set(1, 127);
			frame.set(6, (length >> 24) & 0xFF);
			frame.set(7, (length >> 16) & 0xFF);
			frame.set(8, (length >> 8) & 0xFF);
			frame.set(9, length & 0xFF);
		}

		frame.blit(header, payload, 0, length);

		try socket.writeBytes(frame) catch (_) shutdown();
	}
}
