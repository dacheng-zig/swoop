const std = @import("std");
const talon = @import("talon");
const zio = @import("zio");

const port: u16 = 19090;
const message_size: usize = 32;

const App = struct {
    pub fn handle(_: *App, request: *talon.http.Request, response: *talon.http.Response) !void {
        var socket = talon.http.ws.upgrade(request, .{ .max_message_size = message_size }) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        while (try socket.read()) |message| switch (message) {
            .text => |text| try socket.writeText(text),
            .binary => |bytes| try socket.writeBinary(bytes),
        };
    }
};

const Server = talon.http.Server(App);

fn signalWatcher(server: *Server, kind: zio.SignalKind) !void {
    var signal = try zio.Signal.init(kind);
    defer signal.deinit();
    try signal.wait();
    server.shutdown();
}

pub fn main(init: std.process.Init) !void {
    const runtime = try zio.Runtime.init(init.gpa, .{
        .stack_pool = .{
            .maximum_size = 8 * 1024 * 1024,
            .committed_size = 64 * 1024,
        },
    });
    defer runtime.deinit();

    const address = try zio.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try talon.TcpListener.listen(address, .{});
    var app: App = .{};
    var server = try Server.init(init.gpa, &app, .{});
    defer server.deinit();

    var signals: zio.Group = .init;
    defer signals.cancel();
    try signals.spawn(signalWatcher, .{ &server, zio.SignalKind.interrupt });
    try signals.spawn(signalWatcher, .{ &server, zio.SignalKind.terminate });
    try server.serve(&listener);
}
