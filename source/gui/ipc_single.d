module gui.ipc_single;

// ============================================================================
// Mech-Bob v0.7.4 — Single-Instance Desktop Activation Socket
// Binds `$XDG_RUNTIME_DIR/mech-bob-gui.sock` (`0600`) so clicking the desktop
// launcher, panel applet, or `mech-bob gui` raises/toggles the active window.
// ============================================================================

import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR;
import core.stdc.string : memset, strncpy, strlen;
import core.sys.posix.fcntl : fcntl, F_GETFL, F_SETFL, O_NONBLOCK;
import core.sys.posix.sys.socket : socket, bind, listen, accept, connect, send, recv, AF_UNIX, SOCK_STREAM, sockaddr, socklen_t;
import core.sys.posix.sys.stat : chmod;
import core.sys.posix.sys.un : sockaddr_un;
import core.sys.posix.unistd : close, unlink, getuid;
import std.format : format;
import std.process : environment;
import std.string : strip, toStringz;

string resolveGuiSingleInstanceSocketPath() {
    string xdg = environment.get("XDG_RUNTIME_DIR", "").strip();
    if (xdg.length > 0 && xdg.length < 80) {
        return xdg ~ "/mech-bob-gui.sock";
    }
    return format("/tmp/mech-bob-gui-%u.sock", cast(uint)getuid());
}

/// Try to send an activation command (`PRESENT`, `TOGGLE`, `PRESENT_DECK`, `TOGGLE_MIC`, `ORDER_66`, `QUIT`)
/// to an already-running `mech-bob-gui` instance. Returns `true` if a live instance accepted it.
bool sendToRunningGuiInstance(string sockPath, string cmd) nothrow {
    if (sockPath.length == 0 || sockPath.length >= 104) return false;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;

    sockaddr_un addr;
    memset(&addr, 0, addr.sizeof);
    addr.sun_family = AF_UNIX;
    for (size_t i = 0; i < sockPath.length && i + 1 < addr.sun_path.length; ++i) {
        addr.sun_path[i] = sockPath[i];
    }

    if (connect(fd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof) != 0) {
        close(fd);
        return false;
    }

    char[64] line = 0;
    size_t n = 0;
    for (size_t i = 0; i < cmd.length && n + 2 < line.length; ++i) {
        line[n++] = cmd[i];
    }
    line[n++] = '\n';
    ptrdiff_t w = send(fd, line.ptr, n, 0);
    close(fd);
    return w > 0;
}

final class SingleInstanceServer {
    private string _sockPath;
    private int    _listenFd = -1;

    this(string sockPath) {
        _sockPath = sockPath;
    }

    ~this() {
        stop();
    }

    bool start() nothrow {
        if (_sockPath.length == 0 || _sockPath.length >= 104) return false;
        char[108] zPath = 0;
        for (size_t i = 0; i < _sockPath.length; ++i) zPath[i] = _sockPath[i];
        unlink(zPath.ptr);

        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return false;

        sockaddr_un addr;
        memset(&addr, 0, addr.sizeof);
        addr.sun_family = AF_UNIX;
        for (size_t i = 0; i < _sockPath.length && i + 1 < addr.sun_path.length; ++i) {
            addr.sun_path[i] = _sockPath[i];
        }

        if (bind(fd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof) != 0) {
            close(fd);
            return false;
        }
        chmod(zPath.ptr, 0x180 /* 0600 */);

        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

        if (listen(fd, 8) != 0) {
            close(fd);
            unlink(zPath.ptr);
            return false;
        }

        _listenFd = fd;
        return true;
    }

    void stop() nothrow {
        if (_listenFd >= 0) {
            close(_listenFd);
            _listenFd = -1;
            if (_sockPath.length > 0 && _sockPath.length < 104) {
                char[108] zPath = 0;
                for (size_t i = 0; i < _sockPath.length; ++i) zPath[i] = _sockPath[i];
                unlink(zPath.ptr);
            }
        }
    }

    /// Non-blocking drain of pending single-instance commands (called cleanly from GTK timer)
    string[] pollCommands() {
        string[] cmds;
        if (_listenFd < 0) return cmds;
        for (int iter = 0; iter < 8; ++iter) {
            int cfd = accept(_listenFd, null, null);
            if (cfd < 0) break;
            int fl = fcntl(cfd, F_GETFL, 0);
            if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);

            char[128] buf = 0;
            ptrdiff_t nr = recv(cfd, buf.ptr, buf.length - 1, 0);
            close(cfd);
            if (nr > 0) {
                string raw = (cast(const(char)[])buf[0 .. cast(size_t)nr]).idup.strip();
                if (raw.length > 0) cmds ~= raw;
            }
        }
        return cmds;
    }
}
