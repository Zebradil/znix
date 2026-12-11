import Gio from "gi://Gio";
import GLib from "gi://GLib";
import System from "system";

const bus = Gio.DBus.system;
const login = "org.freedesktop.login1";
const manager = `${login}.Manager`;
const session = `${login}.Session`;
const loginPath = "/org/freedesktop/login1";
const power = "org.freedesktop.UPower";
const powerPath = "/org/freedesktop/UPower";
const properties = "org.freedesktop.DBus.Properties";
let inhibitor = null;

function call(name, path, iface, method, args = null) {
    return bus.call_sync(name, path, iface, method, args, null,
        Gio.DBusCallFlags.NONE, -1, null).recursiveUnpack();
}

function hasSshSession() {
    const [sessions] = call(login, loginPath, manager, "ListSessions");
    return sessions.some(([, , , , path]) => {
        try {
            const [props] = call(login, path, properties, "GetAll", new GLib.Variant("(s)", [session]));
            return props.Remote && props.Service === "sshd" && props.State !== "closing";
        } catch (error) {
            // A session can disappear between ListSessions and GetAll.
            const name = Gio.DBusError.get_remote_error(error);
            if (name === "org.freedesktop.DBus.Error.UnknownObject" || name === "org.freedesktop.DBus.Error.UnknownMethod")
                return false;
            throw error;
        }
    });
}

function release() {
    if (inhibitor !== null) {
        GLib.close(inhibitor);
        inhibitor = null;
    }
}

function refresh() {
    try {
        const [onBattery] = call(power, powerPath, properties, "Get", new GLib.Variant("(ss)", [power, "OnBattery"]));
        if (onBattery || !hasSshSession()) {
            release();
        } else if (inhibitor === null) {
            const [result, descriptors] = bus.call_with_unix_fd_list_sync(login, loginPath, manager, "Inhibit",
                new GLib.Variant("(ssss)", ["sleep", "ssh-sleep-inhibitor", "SSH session open on AC power", "block"]),
                null, Gio.DBusCallFlags.NONE, -1, null, null);
            // Own the descriptor so closing it releases the inhibitor immediately.
            inhibitor = descriptors.steal_fds()[result.recursiveUnpack()[0]];
        }
    } catch (error) {
        logError(error);
        System.exit(1);
    }
}

const flags = Gio.DBusSignalFlags.NONE;
function watchProperty(name, path, iface, property) {
    bus.signal_subscribe(name, properties, "PropertiesChanged", path, iface, flags,
        (_bus, _sender, _path, _iface, _signal, args) => {
            const [, changed, invalidated] = args.recursiveUnpack();
            if (property in changed || invalidated.includes(property))
                refresh();
        });
}

bus.signal_subscribe(login, manager, "SessionNew", loginPath, null, flags, refresh);
bus.signal_subscribe(login, manager, "SessionRemoved", loginPath, null, flags, refresh);
watchProperty(login, null, session, "State");
watchProperty(power, powerPath, power, "OnBattery");
for (const name of [login, power]) {
    bus.signal_subscribe("org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged",
        "/org/freedesktop/DBus", name, flags, (_bus, _sender, _path, _iface, _signal, args) => {
            const [, , owner] = args.recursiveUnpack();
            release();
            if (owner)
                refresh();
        });
}

refresh();
GLib.MainLoop.new(null, false).run();
