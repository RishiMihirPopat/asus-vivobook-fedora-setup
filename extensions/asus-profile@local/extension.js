import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import * as QuickSettings from 'resource:///org/gnome/shell/ui/quickSettings.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const BUS_NAME = 'xyz.ljones.Asusd';
const OBJECT_PATH = '/xyz/ljones';
const PLATFORM_IFACE = `
<node>
  <interface name="xyz.ljones.Platform">
    <method name="NextPlatformProfile"/>
    <property name="PlatformProfile" type="u" access="readwrite"/>
    <property name="PlatformProfileChoices" type="au" access="read"/>
    <property name="ChangePlatformProfileOnAc" type="b" access="readwrite"/>
    <property name="ChangePlatformProfileOnBattery" type="b" access="readwrite"/>
  </interface>
</node>`;

const PlatformProxy = Gio.DBusProxy.makeProxyWrapper(PLATFORM_IFACE);

// Verified against asusd 6.3.8: Balanced=0, Performance=1, Quiet=2
const PROFILES = [
    {
        id: 1,
        name: 'Performance',
        menuLabel: 'Performance  ·  Max TDP',
        iconFile: 'asus-fan-performance-symbolic.svg',
        toggleClass: 'asus-mode-performance',
        indicatorClass: 'asus-indicator-performance',
    },
    {
        id: 0,
        name: 'Balanced',
        menuLabel: 'Balanced  ·  Standard',
        iconFile: 'asus-fan-balanced-symbolic.svg',
        toggleClass: 'asus-mode-balanced',
        indicatorClass: 'asus-indicator-balanced',
    },
    {
        id: 2,
        name: 'Quiet',
        menuLabel: 'Quiet  ·  Low Noise',
        iconFile: 'asus-fan-quiet-symbolic.svg',
        toggleClass: 'asus-mode-quiet',
        indicatorClass: 'asus-indicator-quiet',
    },
];

const MODE_CLASSES = PROFILES.map(p => p.toggleClass);
const INDICATOR_CLASSES = PROFILES.map(p => p.indicatorClass).filter(Boolean);
const PROFILE_BY_ID = new Map(PROFILES.map(p => [p.id, p]));
const CYCLE_ORDER = [2, 0, 1]; // Quiet -> Balanced -> Performance

function loadIcon(extPath, iconFile) {
    return Gio.icon_new_for_string(`${extPath}/icons/${iconFile}`);
}

const AsusProfileToggle = GObject.registerClass(
class AsusProfileToggle extends QuickSettings.QuickMenuToggle {
    _init(indicator, extPath) {
        const defaultIcon = loadIcon(extPath, 'asus-fan-balanced-symbolic.svg');

        super._init({
            title: 'ASUS Thermal',
            subtitle: 'Connecting…',
            gicon: defaultIcon,
            toggleMode: false,
        });

        this.add_style_class_name('asus-profile-toggle');

        this._parentIndicator = indicator;
        this._extPath = extPath;
        this._icons = new Map(
            PROFILES.map(p => [p.id, loadIcon(extPath, p.iconFile)])
        );
        this._proxy = null;
        this._proxySignalIds = [];
        this._profileItems = new Map();
        this._updatingAutoSwitch = false;
        this._destroyed = false;

        this.menu.setHeader(defaultIcon, 'ASUS Thermal', 'EC Fan & TDP Profile');

        this._profileSection = new PopupMenu.PopupMenuSection();
        for (const profile of PROFILES) {
            const item = new PopupMenu.PopupImageMenuItem(
                profile.menuLabel,
                this._icons.get(profile.id)
            );
            item.connect('activate', () => this._setProfile(profile.id));
            this._profileSection.addMenuItem(item);
            this._profileItems.set(profile.id, item);
        }
        this.menu.addMenuItem(this._profileSection);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._autoSwitchItem = new PopupMenu.PopupSwitchMenuItem('Auto-switch on AC / Battery', false);
        this._autoSwitchItem.connect('toggled', (_item, state) => {
            if (this._updatingAutoSwitch)
                return;
            this._setAutoSwitch(state);
        });
        this.menu.addMenuItem(this._autoSwitchItem);

        this.connect('clicked', () => this._cycleProfile());

        this._initProxy();
    }

    _initProxy() {
        new PlatformProxy(
            Gio.DBus.system,
            BUS_NAME,
            OBJECT_PATH,
            (proxy, error) => {
                if (this._destroyed)
                    return;

                if (error) {
                    console.error(`[asus-profile] Failed to connect to ${BUS_NAME}: ${error.message}`);
                    this.subtitle = 'asusd unavailable';
                    this.reactive = false;
                    return;
                }

                this._proxy = proxy;
                this._proxySignalIds.push(
                    this._proxy.connect('g-properties-changed', () => this._sync()),
                    this._proxy.connect('notify::g-name-owner', () => this._sync())
                );
                this._sync();
            }
        );
    }

    _getAvailableProfileIds() {
        const choices = this._proxy?.PlatformProfileChoices;
        if (Array.isArray(choices) && choices.length > 0) {
            const available = CYCLE_ORDER.filter(id => choices.includes(id));
            if (available.length > 0)
                return available;
        }
        return CYCLE_ORDER;
    }

    _setProfile(profileId) {
        if (!this._proxy || !this._proxy.g_name_owner)
            return;

        this._proxy.call(
            'org.freedesktop.DBus.Properties.Set',
            new GLib.Variant('(ssv)', [
                'xyz.ljones.Platform',
                'PlatformProfile',
                new GLib.Variant('u', profileId),
            ]),
            Gio.DBusCallFlags.NONE,
            -1,
            null,
            (proxy, res) => {
                try {
                    proxy.call_finish(res);
                } catch (e) {
                    console.error(`[asus-profile] Failed to set profile ${profileId}: ${e.message}`);
                }
            }
        );
    }

    _cycleProfile() {
        if (!this._proxy || !this._proxy.g_name_owner)
            return;

        const order = this._getAvailableProfileIds();
        const cur = this._proxy.PlatformProfile;
        const idx = order.indexOf(cur);
        const next = order[(idx + 1) % order.length];
        this._setProfile(next);
    }

    _setAutoSwitch(enabled) {
        if (!this._proxy || !this._proxy.g_name_owner)
            return;

        for (const prop of ['ChangePlatformProfileOnAc', 'ChangePlatformProfileOnBattery']) {
            this._proxy.call(
                'org.freedesktop.DBus.Properties.Set',
                new GLib.Variant('(ssv)', [
                    'xyz.ljones.Platform',
                    prop,
                    new GLib.Variant('b', enabled),
                ]),
                Gio.DBusCallFlags.NONE,
                -1,
                null,
                (proxy, res) => {
                    try {
                        proxy.call_finish(res);
                    } catch (e) {
                        console.error(`[asus-profile] Failed to set ${prop}: ${e.message}`);
                    }
                }
            );
        }
    }

    _applyModeStyle(activeClass) {
        for (const cls of MODE_CLASSES) {
            if (cls === activeClass)
                this.add_style_class_name(cls);
            else
                this.remove_style_class_name(cls);
        }
    }

    _sync() {
        if (this._destroyed)
            return;

        const available = Boolean(this._proxy && this._proxy.g_name_owner);
        this.reactive = available;

        if (!available) {
            this.subtitle = 'asusd offline';
            this.checked = false;
            this._applyModeStyle(null);
            this._parentIndicator.setIndicatorState(null, null);
            return;
        }

        const currentId = this._proxy.PlatformProfile;
        const profile = PROFILE_BY_ID.get(currentId) ?? {
            id: currentId,
            name: `Profile ${currentId}`,
            toggleClass: 'asus-mode-balanced',
            indicatorClass: null,
        };
        const icon = this._icons.get(currentId) ?? this._icons.get(0);

        this.subtitle = profile.name;
        this.gicon = icon;
        // Let our custom stylesheet control the thermal tinting rather than GNOME's pink accent
        this.checked = false;
        this._applyModeStyle(profile.toggleClass);
        this.menu.setHeader(icon, 'ASUS Thermal', `EC Fan & TDP · ${profile.name}`);

        const allowed = new Set(this._getAvailableProfileIds());
        for (const [id, item] of this._profileItems.entries()) {
            item.visible = allowed.has(id);
            item.setOrnament(
                id === currentId ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE
            );
        }

        const autoOn = Boolean(
            this._proxy.ChangePlatformProfileOnAc && this._proxy.ChangePlatformProfileOnBattery
        );
        this._updatingAutoSwitch = true;
        this._autoSwitchItem.setToggleState(autoOn);
        this._updatingAutoSwitch = false;

        this._parentIndicator.setIndicatorState(profile, icon);
    }

    destroy() {
        this._destroyed = true;
        if (this._proxy) {
            for (const id of this._proxySignalIds)
                this._proxy.disconnect(id);
            this._proxySignalIds = [];
            this._proxy = null;
        }
        super.destroy();
    }
});

const AsusProfileIndicator = GObject.registerClass(
class AsusProfileIndicator extends QuickSettings.SystemIndicator {
    _init(extPath) {
        super._init();

        this._dotIcon = loadIcon(extPath, 'asus-dot-symbolic.svg');
        this._indicator = this._addIndicator();
        this._indicator.gicon = this._dotIcon;
        this._indicator.visible = false;

        this._toggle = new AsusProfileToggle(this, extPath);
        this.quickSettingsItems.push(this._toggle);
    }

    setIndicatorState(profile, _gicon) {
        for (const cls of INDICATOR_CLASSES)
            this._indicator.remove_style_class_name(cls);

        if (!profile) {
            this._indicator.visible = false;
            return;
        }

        this._indicator.gicon = this._dotIcon;
        if (profile.indicatorClass)
            this._indicator.add_style_class_name(profile.indicatorClass);
        this._indicator.visible = true;
    }

    destroy() {
        this.quickSettingsItems.forEach(item => item.destroy());
        this.quickSettingsItems = [];
        super.destroy();
    }
});

export default class AsusProfileExtension extends Extension {
    enable() {
        this._indicator = new AsusProfileIndicator(this.path);
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }
}
