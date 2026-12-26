import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Networking
import qs.Ui
import qs.Commons
import qs.Commons as Commons
import "Model.js" as Model

Panel {
  id: root
  moduleName: "omarchy.network"
  ipcTarget: "omarchy.network"
  // manageIpc: false so this panel can own the single IpcHandler the target
  // permits — needed for the toggleNetwork method below.
  manageIpc: false

  // Centralized close so callers can't forget to drop the passphrase prompt.
  function close() {
    root.controller.hide()
    cancelPasswordPrompt()
  }

  function cancelPasswordPrompt() {
    passwordSsid = ""
    passwordText = ""
    identityText = ""
    caMode = "system"
    caFilePath = ""
    domainText = ""
    // Staged for the enterprise process's stdin: if it never started, the
    // passphrase would linger here after the prompt is gone.
    enterpriseConnect.secret = ""
  }

  // Live connection details from `ip` / /sys / iw.
  property var info: ({})  // { iface, type, ip, prefix, gateway, speed, duplex, ssid, signal, freq, bitrate, rx_bytes, tx_bytes, router_ping_ms, internet_ping_ms }

  // Throughput tracking. Rates are computed as deltas between successive
  // `omarchy-network-status --verbose` samples (~2s apart via detailsPoll).
  // We hold "prev" alongside a timestamp so the first sample after open or
  // after an interface switch doesn't manufacture a spike.
  property real prevRxBytes: 0
  property real prevTxBytes: 0
  property real prevSampleTime: 0
  property string prevIface: ""
  property real downloadRate: 0  // bytes/sec
  property real uploadRate: 0    // bytes/sec
  property string pingIface: ""
  property var routerPingSamples: []
  property var internetPingSamples: []
  property real routerPingLatency: -1
  property real internetPingLatency: -1
  property int internetPingPacketLoss: 0
  readonly property int pingHistoryWindow: 24
  readonly property int pingAverageWindow: 5
  readonly property bool hasInternetPing: internetPingSamples.length > 0
  // Every stat row stays mounted whether or not there is data behind it, so a
  // sample arriving late never reflows the grid. This says whether the numbers
  // are real yet or the row should read "--".
  readonly property bool hasTransferStats: info.rx_bytes !== undefined
  property int connectionPhraseIndex: 0
  readonly property var connectionPhrases: [
    "Wiring bits",
    "Handling packets",
    "Sorting frames",
    "Hauling bytes",
    "Routing crumbs",
    "Counting collisions",
    "Bending light",
  ]
  readonly property string connectionPhrase: connectionPhrases[connectionPhraseIndex % connectionPhrases.length]
  readonly property bool networkManagerAvailable: Networking.backend === NetworkBackendType.NetworkManager
  readonly property var networkDevices: Networking.devices ? Networking.devices.values : []
  // Adapter switcher: expose every Wi-Fi radio so the header dropdown can
  // flip between e.g. Wi-Fi / Wi-Fi 2.
  readonly property var wifiDevices: (networkDevices || []).filter(function(d) { return d && d.type === DeviceType.Wifi })
  property int adapterIndex: 0
  // findDevice() scans the same networkDevices list, so an empty wifiDevices
  // means the fallback could only ever return null anyway.
  readonly property var wifiDevice: wifiDevices.length > 0 ? wifiDevices[Math.max(0, Math.min(adapterIndex, wifiDevices.length - 1))] : null
  function adapterIface(device) {
    if (!device) return ""
    if (device["interface"]) return String(device["interface"])
    if (device.interfaceName) return String(device.interfaceName)
    if (device.name) return String(device.name)
    return ""
  }
  // Labels are derived from iface names in Model.adapterNames so the dedup
  // logic is unit-testable. USB path names end in uN (wlp0s20f0u1, the
  // TP-Link dongle) -> "Wi-Fi 2"; PCI radios -> "Wi-Fi". The dropdown
  // resolves the chosen option back to an index by name, so colliding labels
  // (two PCI radios, wlx* USB dongles, 3+ adapters) would make every radio
  // after the first unreachable — they fall back to numbering.
  readonly property var adapterNames: Model.adapterNames(wifiIfaces)
  onWifiDevicesChanged: {
    if (adapterIndex > wifiDevices.length - 1) adapterIndex = Math.max(0, wifiDevices.length - 1)
    // The radio an action was running on vanished: its connect can never
    // complete now, so release the busy state instead of freezing every row
    // until the 30s timeout.
    if (actionIface !== "" && wifiIfaces.indexOf(actionIface) === -1) {
      actionTimeout.stop()
      actionSsid = ""
      actionKind = ""
      actionIface = ""
      actionNetwork = null
    }
    // A suppressed adapter that vanished has nothing to restore — its device
    // object carries a fresh autoconnect flag if it ever comes back.
    if (suppressedAutoconnectIface !== "" && wifiIfaces.indexOf(suppressedAutoconnectIface) === -1) {
      suppressedAutoconnectIface = ""
    }
    // wifiIfaces membership feeds displayConnected; a radio vanishing can
    // lift or apply the route-owner override without any scan change.
    syncWifiNetworks()
  }
  onAdapterIndexChanged: {
    // The passphrase prompt lives inside a network row; switching adapters
    // rebuilds the list, the row vanishes, and keyCatcher stays blocked by
    // the orphaned prompt state — Esc would reach nothing. Drop the prompt.
    if (passwordSsid !== "") cancelPasswordPrompt()
    // The list now shows a different radio. Disarm the wifi cursor so a stray
    // Enter/Space after the switch can't fire connect/disconnect on a row that
    // was highlighted on the previous adapter.
    cursorActive = false
    wifiActionFocused = false
    if (focusSection === "wifi") focusSection = "dns"
  }
  readonly property string selectedIface: adapterIface(wifiDevice)
  readonly property var wifiIfaces: (wifiDevices || []).map(function(d) { return adapterIface(d) })
  // Default-route interface as a plain string. The displayed Connected flag
  // follows it (Model.displayConnected), so rows rebuild when it changes.
  readonly property string routeIface: info.iface || ""
  readonly property bool isNonWifiRoute: routeIface !== "" && wifiIfaces.indexOf(routeIface) === -1
  // `info` always describes the default route. When it is Wi-Fi on the other
  // radio (dropdown views the idle adapter), the stats grid shows "--"
  // instead of the other adapter's numbers. Non-Wi-Fi routes stay global.
  readonly property bool selectedIsActiveRoute: routeIface !== "" && routeIface === selectedIface
  readonly property bool statsForSelected: isNonWifiRoute || routeIface === "" || selectedIsActiveRoute
  readonly property var wifiNetworkObjects: wifiDevice && wifiDevice.networks ? wifiDevice.networks.values : []
  readonly property string wifiStateKey: Model.wifiStateKey(wifiNetworkObjects)
  readonly property var connectedWifiNetwork: findConnectedWifiNetwork()
  // Header and bar-icon state reflects the live connection on any radio,
  // not the dropdown selection. The list and the stats grid are per-adapter;
  // the hero must stay truthful when viewing the idle radio. `networks`
  // needs the scanner, so `anyWifiDeviceConnected` (a device flag, always
  // live) drives `kind` while the network object only feeds the signal bars.
  readonly property var activeWifiNetwork: findAnyConnectedWifiNetwork()
  readonly property bool anyWifiDeviceConnected: isAnyWifiDeviceConnected()
  property var wifiNetworks: []
  property bool scanning: false
  property bool wifiStationAvailable: false
  property string dnsProvider: ""
  property string pendingDnsProvider: ""
  // Wi-Fi band state from `omarchy-network-band`. `bandCurrent` is the band
  // the radio is actually on; `bandSelected` is the pinned choice ("auto" when
  // nothing is pinned), and the two differ whenever Auto is in effect.
  property string bandCurrent: ""
  property string bandSelected: "auto"
  property var bandAvailable: []
  property string pendingBand: ""

  // Per-row in-flight state. `actionSsid` flips on for the row whose action
  // is currently running so it can render "Connecting…" / "Disconnecting…" /
  // "Forgetting…". `passwordSsid` is the row currently expanded into
  // password-entry mode; we keep it open across refresh cycles so a slow scan
  // doesn't collapse the input the user is typing into. Rows must gate
  // comparisons on the matching `*Kind`/`*Reason` being non-empty so a
  // hidden-SSID row (ssid == "") doesn't collide with the "" defaults.
  property string actionSsid: ""
  property string actionKind: ""  // "connect" | "disconnect" | "forget"
  // Interface the in-flight action was started from, resolved off the
  // network object's own device (not just the dropdown) so even the global
  // disconnect() fallback binds to the right radio. Connect uses it to drop
  // the other radio on success; the completion/failure checks use it to
  // ignore same-named networks on the adapter currently being viewed.
  property string actionIface: ""
  // The WifiNetwork the in-flight action was started on. Row delegates only
  // exist for the adapter shown in the dropdown and vanish when it flips
  // mid-flight, so a root-level Connections watches this object directly.
  property var actionNetwork: null
  // Iface whose NetworkManager autoconnect is suppressed because it is the
  // currently-viewed idle adapter. Restored the moment it stops being the
  // idle selection, the panel closes, it comes up by any means, or the
  // plugin is destroyed — never left applied.
  property string suppressedAutoconnectIface: ""
  property string failureSsid: ""
  property string failureReason: ""
  // Adapter the failure belonged to — a same-named SSID on the other radio
  // must not inherit the Retry badge.
  property string failureIface: ""
  property string passwordSsid: ""
  property string passwordText: ""
  property string identityText: ""
  // 802.1X server verification for the enterprise prompt. caMode "system"
  // verifies the RADIUS server against the OS trust store, "file" against
  // caFilePath; "none" sets no CA at all and is insecure. domainText pins
  // the server certificate name via 802-1x.domain-suffix-match.
  property string caMode: "system"
  property string caFilePath: ""
  property string domainText: ""

  // ConnectionFailReason values as a plain object, so Model.js helpers stay
  // pure JS and Node-testable.
  readonly property var connectionFailReasons: ({
    NoSecrets: ConnectionFailReason.NoSecrets,
    WifiAuthTimeout: ConnectionFailReason.WifiAuthTimeout,
    WifiNetworkLost: ConnectionFailReason.WifiNetworkLost,
    WifiClientDisconnected: ConnectionFailReason.WifiClientDisconnected,
    WifiClientFailed: ConnectionFailReason.WifiClientFailed
  })

  // True while any wifi action is mid-flight. Rows
  // disable themselves on this so clicks on the other rows don't silently
  // no-op against runNetworkAction's serialized guard.
  readonly property bool busy: actionKind !== ""

  // Index into `wifiNetworks` for keyboard navigation. -1 = no selection.
  property int selectedIndex: -1
  property var cursorSsid: null
  property bool wifiActionFocused: false
  property bool cursorActive: false

  // Keyboard focus zone for the panel. j/k crosses row boundaries:
  // header actions ⇄ band ⇄ DNS row ⇄ Wi-Fi networks. h/l move
  // within header actions, band pills, or DNS providers.
  property string focusSection: "dns"  // "header" | "band" | "dns" | "wifi"
  property int headerIndex: 0
  readonly property bool canDisconnect: !!activeWifiNetwork
  readonly property bool headerHasDisconnect: false
  // No network object to inspect when the connected radio's scan list is
  // empty (the scanner only runs on the selected adapter) — offer share
  // anyway and let omarchy.wifiqr deal with enterprise, which can't be QR'd.
  readonly property bool canShareWifi: (info.type === "wifi" || isNonWifiRoute)
    && (activeWifiNetwork ? canShareNetwork(activeWifiNetwork) : anyWifiDeviceConnected)
  // The hero switch is the Wi-Fi radio, so it only exists when there is a
  // radio to switch. On a wired box it would otherwise sit there reading
  // "off" beside a perfectly live Ethernet connection.
  readonly property bool canToggleWifi: networkManagerAvailable && wifiStationAvailable
  readonly property int qrHeaderIndex: canShareWifi ? 0 : -1
  readonly property int speedHeaderIndex: canRunSpeedTest ? (canShareWifi ? 1 : 0) : -1
  readonly property int toggleHeaderIndex: canToggleWifi ? (canShareWifi ? 1 : 0) + (canRunSpeedTest ? 1 : 0) : -1
  readonly property int headerActionCount: (canShareWifi ? 1 : 0) + (canRunSpeedTest ? 1 : 0) + (canToggleWifi ? 1 : 0)
  readonly property bool qrHeaderHasCursor: cursorActive && focusSection === "header" && headerIndex === qrHeaderIndex
  readonly property bool speedHeaderHasCursor: cursorActive && focusSection === "header" && headerIndex === speedHeaderIndex
  readonly property bool toggleHeaderHasCursor: cursorActive && focusSection === "header" && headerIndex === toggleHeaderIndex
  readonly property string toggleHint: Networking.wifiEnabled ? "Turn Wi-Fi off" : "Turn Wi-Fi on"
  readonly property var dnsProviders: ["DHCP", "Cloudflare", "Google", "Custom"]
  property int dnsIndex: 0
  // ["2.4", "5", ...], or empty when there is nothing to choose between.
  // Wi-Fi only: on Ethernet the band of a secondary radio is not what the
  // panel is describing.
  // `bandBusy` keeps the section mounted across the reconnect a band change
  // causes: `kind` stops being "wifi" for a second or two in the middle of it,
  // and without this the whole segment would vanish and rebuild itself.
  // Worth showing when there is a real choice, or when a pin is in force even
  // though only one band answers right now -- otherwise the Automatic switch
  // vanishes and the pin becomes unclearable from the panel.
  readonly property bool canSelectBand: (kind === "wifi" || bandBusy)
    && (bandAvailable.length > 1 || bandPinned)
  // While a change is in flight, show the state that was asked for rather than
  // the one still in force, so the row answers the click immediately instead of
  // after the reconnect. actionProc puts it back if the change failed.
  readonly property string bandEffective: pendingBand !== "" ? pendingBand : bandSelected
  readonly property bool bandPinned: bandEffective !== "auto"
  // Under Automatic there is nothing to pick, so the pills collapse away and
  // the header states the live band instead.
  readonly property bool bandPillsVisible: canSelectBand && bandPinned
  readonly property string bandSectionTitle: Model.bandSectionTitle(bandEffective, bandCurrent)
  readonly property bool bandBusy: pendingBand !== ""
  // The speed test needs an interface to test, so its hero action only
  // appears once there is one.
  readonly property bool canRunSpeedTest: routeIface !== ""
  property int bandIndex: 0
  // The band section has up to two cursor rows: the Automatic switch on the
  // header line, then the pills. Same shape as wifiActionFocused.
  property bool bandAutoFocused: true

  onHeaderActionCountChanged: clampHeaderIndex()

  // Availability shifts as scans land, so the option list can shrink out from
  // under the cursor. Clamp the index and evacuate the section before it
  // disappears, or the panel is left highlighting nothing.
  onBandAvailableChanged: {
    if (bandIndex > bandAvailable.length - 1) bandIndex = Math.max(0, bandAvailable.length - 1)
  }

  onCanSelectBandChanged: {
    if (!canSelectBand && focusSection === "band") {
      focusSection = "dns"
      bandAutoFocused = true
    }
  }

  // Collapsing the pills out from under the cursor would leave it pointing at
  // nothing, so send it up to the switch that is still on screen.
  onBandPillsVisibleChanged: {
    if (!bandPillsVisible) bandAutoFocused = true
  }

  function clampHeaderIndex() {
    var max = Math.max(0, headerActionCount - 1)
    if (headerIndex > max) headerIndex = max
    if (headerIndex < 0) headerIndex = 0
  }

  function selectHeaderByDelta(delta) {
    headerIndex = Math.max(0, Math.min(headerActionCount - 1, headerIndex + delta))
  }

  function toggleNetwork() {
    if (!networkManagerAvailable) return
    Networking.wifiEnabled = !Networking.wifiEnabled
    Qt.callLater(function() { root.refresh(true) })
  }

  ShellIpc {
    target: "omarchy.network"

    function open() { root.open() }
    function close() { root.close() }
    function show() { root.open() }
    function hide() { root.close() }
    function toggle() { root.toggle() }
    function toggleNetwork() { root.toggleNetwork() }
    // Compat routes for configs that summon the centered cards through the
    // network target; both cards are their own plugins now.
    function showQr() { root.summonWifiQr(true) }
    function speedTest() { root.summonSpeedTest() }
  }

  function activateHeader() {
    if (headerIndex === qrHeaderIndex) summonWifiQr()
    else if (headerIndex === speedHeaderIndex) summonSpeedTest()
    else if (headerIndex === toggleHeaderIndex) toggleNetwork()
  }

  function setHeaderCursor(index) {
    cursorActive = true
    focusSection = "header"
    headerIndex = index
  }

  function selectDnsByDelta(delta) {
    dnsIndex = Math.max(0, Math.min(dnsProviders.length - 1, dnsIndex + delta))
  }

  function activateDns() {
    if (dnsIndex < 0 || dnsIndex >= dnsProviders.length) return
    setDns(dnsProviders[dnsIndex])
  }

  function selectBandByDelta(delta) {
    bandIndex = Math.max(0, Math.min(bandAvailable.length - 1, bandIndex + delta))
  }

  function activateBand() {
    if (bandAutoFocused) {
      toggleBandAuto()
      return
    }
    if (bandIndex < 0 || bandIndex >= bandAvailable.length) return
    setBand(bandAvailable[bandIndex])
  }

  // Switching Automatic off has to commit to something, so it pins whatever
  // band the radio already landed on -- the reading the pills are showing.
  function toggleBandAuto() {
    if (bandSelected !== "auto") {
      setBand("auto")
      return
    }
    if (bandCurrent === "") return
    setBand(bandCurrent)
  }

  // Park the cursor on the pinned band, so opening the panel highlights the
  // pill the user would expect. Under Automatic there are no pills, so the
  // cursor belongs on the switch.
  function syncBandIndex() {
    var idx = bandAvailable.indexOf(bandSelected)
    bandIndex = idx >= 0 ? idx : 0
    bandAutoFocused = !bandPillsVisible
  }

  function bandLabel(band) {
    return Model.bandLabel(band)
  }

  function bandTooltip(band) {
    return Model.bandTooltip(band)
  }

  // Single cursor model: exactly one highlighted spot across the whole
  // panel, located via `focusSection` + (`headerIndex` | `dnsIndex` |
  // `selectedIndex`). Mouse hover and keyboard nav both mutate this state
  // at the root; items never read containsMouse for visuals. See
  // CursorSurface for the shared chrome shared by rows and pills.
  readonly property color hoverFill: bar ? Style.hoverFillFor(bar.foreground, Commons.Color.accent) : "transparent"
  readonly property color selectedFill: bar ? Style.selectedFillFor(bar.foreground, Commons.Color.accent) : "transparent"

  // scannerEnabled lives on the shared WifiDevice, which has no reference
  // counting, and a bar widget is instantiated once per monitor. Tracking the
  // device this instance turned scanning on for keeps the release correct when
  // the panel closes, the device is replaced, or the widget is destroyed —
  // without a closed instance ever claiming the scanner.
  property var scannerDevice: null

  function setScannerEnabled(enabled) {
    var nextDevice = opened ? wifiDevice : null

    if (scannerDevice && scannerDevice !== nextDevice)
      scannerDevice.scannerEnabled = false

    scannerDevice = nextDevice

    if (scannerDevice)
      scannerDevice.scannerEnabled = enabled
  }

  Component.onDestruction: {
    if (scannerDevice) scannerDevice.scannerEnabled = false
    if (suppressedAutoconnectIface !== "") setAutoconnect(suppressedAutoconnectIface, true)
  }

  // The suppressed adapter coming up by any means — a panel connect, an
  // nmcli/nmtui session, or NetworkManager itself — ends its reason for
  // suppression; restore normal autoconnect immediately.
  Connections {
    target: root.wifiDevice
    function onConnectedChanged() { root.suppressAutoconnectForIdleSelection() }
  }

  // KeyboardPanel primes layer-shell focus whenever the panel opens. That's
  // what makes the SUPER+CTRL+W keybind land here with navigation ready.
  onOpenedChanged: {
    if (opened) {
      // Snap the dropdown to the radio actually carrying a connection before
      // the first refresh: a remembered selection only makes sense while
      // that adapter is still connected — otherwise reopening the panel
      // would sit on a dead adapter while the live one is on the other entry.
      var prevDevice = wifiDevice
      adapterIndex = Model.selectConnectedIndex(
        (wifiDevices || []).map(function(d) { return !!(d && d.connected) }),
        adapterIndex)
      var switchedDevice = wifiDevice !== prevDevice
      if (!switchedDevice) suppressAutoconnectForIdleSelection()
      refresh(!switchedDevice)
      selectedIndex = wifiNetworks.length > 0 ? 0 : -1
      wifiActionFocused = false
      focusSection = wifiNetworks.length > 0 ? "wifi" : "dns"
      var idx = dnsProviders.indexOf(dnsProvider)
      dnsIndex = idx >= 0 ? idx : 0
      syncBandIndex()
      cursorActive = false
    } else {
      // Drop a restart armed by this open: without it a close/reopen inside
      // the 100ms window reuses the running timer and re-enables the scanner
      // almost immediately, undoing the deferral #6605 restored.
      scanRestart.stop()
      scanDone.stop()
      networksSyncDebounce.stop()
      // Reset throughput tracking so the next open doesn't compute a fake
      // rate from a sample taken minutes ago.
      prevSampleTime = 0
      downloadRate = 0
      uploadRate = 0
      pingIface = ""
      routerPingSamples = []
      internetPingSamples = []
      routerPingLatency = -1
      internetPingLatency = -1
      internetPingPacketLoss = 0
      setScannerEnabled(false)
      // `opened` is false here, so this restores whatever adapter the panel
      // was suppressing — autoconnect must not stay off after the panel goes
      // away.
      suppressAutoconnectForIdleSelection()
    }
  }

  // When the passphrase prompt closes (Esc / Cancel / success) restore
  // focus to the keyCatcher so j/k/Enter resume working without a click.
  // The KeyboardPanel's focusTarget covers initial popup-open; this handles
  // the inline-editor case where focus was handed off to a child.
  onPasswordSsidChanged: {
    if (passwordSsid === "" && opened) {
      passwordText = ""
      Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
    }
  }

  // Keep selectedIndex valid as scans refresh the network list.
  // If the list empties (station gone, e.g. wifi off), bounce the cursor
  // back to the DNS row so the panel doesn't end up with no cursor at all.
  onWifiNetworksChanged: {
    if (wifiNetworks.length === 0) {
      selectedIndex = -1
      wifiActionFocused = false
      if (focusSection === "wifi") focusSection = "dns"
    } else if (passwordSsid !== "") {
      var passwordIndex = wifiIndexForSsid(passwordSsid)
      if (passwordIndex >= 0) {
        selectedIndex = passwordIndex
        focusSection = "wifi"
      }
    } else if (cursorSsid !== null && wifiIndexForSsid(cursorSsid) >= 0) {
      selectedIndex = wifiIndexForSsid(cursorSsid)
    } else if (selectedIndex >= wifiNetworks.length) {
      selectedIndex = wifiNetworks.length - 1
    } else if (selectedIndex < 0 && opened) {
      selectedIndex = 0
    }

    if (selectedIndex < 0 || selectedIndex >= wifiNetworks.length || !canForgetNetwork(wifiNetworks[selectedIndex])) {
      wifiActionFocused = false
    }
  }

  onWifiDeviceChanged: {
    // Suppress before the scanner goes on: enabling a scan is what gives
    // NetworkManager the visibility it needs to autoconnect the idle radio.
    suppressAutoconnectForIdleSelection()
    if (opened) {
      scanning = true
      setScannerEnabled(false)
      scanRestart.restart()
    } else {
      setScannerEnabled(false)
    }
    syncWifiNetworks()
  }

  // NetworkManager emits per-network updates in bursts during a scan. Coalesce
  // them into one model rebuild instead of re-sorting the whole list and
  // re-rendering the ListView for every individual AP change.
  onWifiNetworkObjectsChanged: if (opened) networksSyncDebounce.restart()
  onWifiStateKeyChanged: if (opened) Qt.callLater(syncWifiNetworks)

  // Rows display Connected only for the route-owning radio, so a route move
  // (other radio takes over, Ethernet/VPN wins, route drops) must repaint
  // them even though the scan list itself is unchanged.
  onRouteIfaceChanged: syncWifiNetworks()

  function selectByDelta(delta) {
    if (wifiNetworks.length === 0) { selectedIndex = -1; return }
    if (selectedIndex < 0) selectedIndex = delta > 0 ? 0 : wifiNetworks.length - 1
    else selectedIndex = Math.max(0, Math.min(wifiNetworks.length - 1, selectedIndex + delta))
    wifiActionFocused = false
  }

  function canForgetNetwork(net) {
    return Model.canForgetNetwork(net)
  }

  function canShareNetwork(net) {
    if (!net || !net.connected) return false
    return net.security !== WifiSecurityType.Wpa2Eap && net.security !== WifiSecurityType.WpaEap
  }

  function selectWifiActionByDelta(delta) {
    if (selectedIndex < 0 || selectedIndex >= wifiNetworks.length) return
    if (!canForgetNetwork(wifiNetworks[selectedIndex])) {
      wifiActionFocused = false
      return
    }
    if (delta > 0) wifiActionFocused = true
    else if (delta < 0) wifiActionFocused = false
  }

  // Enter/Space on the highlighted row. Mirrors row-click semantics:
  // connected → disconnect, credentials-required/unknown → prompt,
  // passwordless/known → connect.
  function activateSelected() {
    if (busy || selectedIndex < 0 || selectedIndex >= wifiNetworks.length) return
    var net = wifiNetworks[selectedIndex]
    if (!net) return
    if (wifiActionFocused && canForgetNetwork(net)) { forget(net); return }
    // Only act on a row that still resolves. disconnect() falls back to
    // connectedWifiNetwork when handed null, so a row left stale by scan churn
    // would otherwise tear down whatever is connected now instead.
    if (net.connected) { disconnectRow(net.ssid); return }
    if (requiresCredentials(net.security) && !net.known) { openPasswordPrompt(net.ssid); return }
    connectDirectly(net.ssid)
  }

  // Bar pill state, derived from the native NetworkManager service so the
  // icon reflects connection changes without polling. Wired is preferred
  // when both are up, matching the default-route device.
  readonly property var wiredDevice: findDevice(DeviceType.Wired)
  // VPN vs every other non-Wi-Fi route: the interface name is the only
  // reliable signal. "Route isn't the wired NIC" is not — bridges (br0,
  // virbr0), bonds, VLANs and a second Ethernet port all fail that test too
  // and would be mislabeled VPN.
  readonly property bool isVpnRoute: Model.isVpnInterface(routeIface)
  readonly property string kind: {
    if (wiredDevice && wiredDevice.connected) return "ethernet"
    if (anyWifiDeviceConnected) return "wifi"
    if (activeWifiNetwork) return "wifi"
    return "disconnected"
  }
  onKindChanged: {
    if (opened && kind === "wifi" && !bandProc.running) {
      bandProc.command = ["omarchy-network-band"]
      bandProc.running = true
    }
  }
  // Signal comes from the network object when the scan list has it; when the
  // panel is closed the list can be empty while the device flag above is
  // still live, so fall back to the cached value instead of flashing weak.
  property int cachedSignalStrength: -1
  readonly property int signalStrength: activeWifiNetwork
    ? Math.round((activeWifiNetwork.signalStrength || 0) * 100)
    : cachedSignalStrength
  onActiveWifiNetworkChanged: {
    if (activeWifiNetwork) cachedSignalStrength = Math.round((activeWifiNetwork.signalStrength || 0) * 100)
  }

  function copyToClipboard(value) {
    if (!value || !root.bar) return
    Quickshell.execDetached(["bash", "-c", "printf %s " + Util.shellQuote(value) + " | wl-copy"])
  }

  readonly property string icon: Model.connectionIcon(kind, signalStrength)

  // The share card is its own panel plugin (omarchy.wifiqr) so a replacement
  // design can take it over; summon() routes to whichever implementation is
  // enabled. The panel's own button pins the interface it is showing. The
  // IPC route forces self-detection instead: details polling stops while the
  // panel is closed, so its cached interface can be stale.
  function summonWifiQr(forceDetect) {
    controller.hide()
    cancelPasswordPrompt()
    var payload = {}
    if (!forceDetect && info.type === "wifi" && info.iface) {
      payload.iface = info.iface
      if (info.ssid) payload.ssid = info.ssid
    }
    bar.shell.summon("omarchy.wifiqr", JSON.stringify(payload))
  }

  function refresh(scanWifi) {
    if (scanWifi === undefined) scanWifi = false
    if (opened) {
      if (!detailsProc.running) detailsProc.running = true
      if (!dnsProc.running) {
        dnsProc.command = ["omarchy-dns"]
        dnsProc.running = true
      }
      if ((kind === "wifi" || bandBusy) && !bandProc.running) {
        bandProc.command = ["omarchy-network-band"]
        bandProc.running = true
      }
    }
    // A closed panel has no nearby-network list to fill, and bare refresh()
    // reaches here from action completion, timeouts and construction.
    if (opened && wifiDevice) {
      if (scanWifi) {
        scanning = true
        setScannerEnabled(false)
        scanRestart.restart()
      } else if (!scanRestart.running) {
        setScannerEnabled(true)
      }
    }
    syncWifiNetworks()
  }

  function formatHeaderSpeed(mbps) {
    return Model.formatHeaderSpeed(mbps)
  }

  function formatHeaderFreq(mhz) {
    return Model.formatHeaderFreq(mhz)
  }

  function headerDetail() {
    return Model.headerDetail(info)
  }

  function updateDetails(raw) {
    var next = Model.parseKeyValue(raw)

    // A band change tears the link down and brings it back, and the status
    // command reports nothing at all while there is no route. Publishing that
    // would blank every stat and unmount the whole section mid-toggle, so the
    // last good sample stands until the reconnect settles. A real disconnect is
    // still reported, because nothing is in flight then.
    if (bandBusy && !next.iface) return

    info = next
    updateThroughput(next)
    updatePingLatency(next)
  }

  function updateThroughput(next) {
    var state = Model.throughputState({
      prevIface: prevIface,
      prevRxBytes: prevRxBytes,
      prevTxBytes: prevTxBytes,
      prevSampleTime: prevSampleTime,
      downloadRate: downloadRate,
      uploadRate: uploadRate
    }, next, Date.now() / 1000)

    prevIface = state.prevIface
    prevRxBytes = state.prevRxBytes
    prevTxBytes = state.prevTxBytes
    prevSampleTime = state.prevSampleTime
    downloadRate = state.downloadRate
    uploadRate = state.uploadRate
  }

  function updatePingLatency(next) {
    var state = Model.pingLatencyState({
      pingIface: pingIface,
      routerPingSamples: routerPingSamples,
      internetPingSamples: internetPingSamples
    }, next, pingHistoryWindow, pingAverageWindow)

    pingIface = state.pingIface
    routerPingSamples = state.routerPingSamples
    internetPingSamples = state.internetPingSamples
    routerPingLatency = state.routerPingLatency
    internetPingLatency = state.internetPingLatency
    internetPingPacketLoss = state.internetPingPacketLoss
  }

  function formatBytes(bytes) {
    return Model.formatBytes(bytes)
  }

  function formatRate(bytesPerSec) {
    return Model.formatRate(bytesPerSec)
  }

  function formatPingLatency(ms) {
    return Model.formatPingLatency(ms, hasInternetPing)
  }

  function formatPacketLoss(percent) {
    return Model.formatPacketLoss(percent, hasInternetPing)
  }

  // Prefer a connected device: a machine can expose several NICs of the
  // same type (e.g. an idle onboard port alongside the active adapter),
  // and the first-enumerated one may be carrierless.
  function findDevice(type) {
    var devices = networkDevices || []
    var fallback = null
    for (var i = 0; i < devices.length; i++) {
      var device = devices[i]
      if (!device || device.type !== type) continue
      if (device.connected) return device
      if (!fallback) fallback = device
    }
    return fallback
  }

  function findConnectedWifiNetwork() {
    var networks = wifiNetworkObjects || []
    for (var i = 0; i < networks.length; i++) {
      if (networks[i] && networks[i].connected) return networks[i]
    }
    return null
  }

  // Device-flag check: true if any radio reports connected, regardless of
  // whether its scan list (which needs the scanner) currently has entries.
  // This is what keeps the bar icon on "wifi" when the panel is closed or
  // the dropdown views the idle adapter.
  function isAnyWifiDeviceConnected() {
    var devices = wifiDevices || []
    // Also read the per-selection objects so the binding refreshes with them.
    var selected = connectedWifiNetwork
    if (selected) return true
    for (var i = 0; i < devices.length; i++) {
      var device = devices[i]
      if (device && device.connected) return true
    }
    return false
  }

  // Global equivalent of findConnectedWifiNetwork: scans every radio so the
  // header stays "wifi" while the dropdown views the idle adapter. Prefers
  // the radio carrying the default route (info.iface) when both are up.
  function findAnyConnectedWifiNetwork() {
    // Explicit reads so the binding re-evaluates when the selection or the
    // default route changes, even on early returns below.
    var selected = connectedWifiNetwork
    var selectedObjects = wifiNetworkObjects
    var currentRouteIface = root.routeIface
    var devices = wifiDevices || []
    var fallback = null
    for (var i = 0; i < devices.length; i++) {
      var device = devices[i]
      if (!device) continue
      // Read the device flag so scanner-off changes still re-evaluate.
      var devConnected = !!device.connected
      var networks = (device.networks) ? device.networks.values : []
      // Keep the dependency on the selected device's list explicit.
      if (device === wifiDevice) networks = selectedObjects || networks
      for (var j = 0; j < networks.length; j++) {
        if (networks[j] && networks[j].connected) {
          if (!fallback) fallback = networks[j]
          if (currentRouteIface !== "" && adapterIface(device) === currentRouteIface) return networks[j]
        }
      }
      if (devConnected && !fallback && selected && device === wifiDevice) fallback = selected
    }
    if (fallback) return fallback
    return selected
  }

  function syncWifiNetworks() {
    var nets = []
    var networks = wifiNetworkObjects || []

    for (var i = 0; i < networks.length; i++) {
      var network = networks[i]
      if (!network) continue
      checkActionCompletion(network)
      var row = Model.wifiRow(network)
      if (row) {
        row.connected = Model.displayConnected(row.connected, selectedIface, routeIface, wifiIfaces)
        nets.push(row)
      }
    }
    var sorted = Model.sortWifiRows(nets, passwordSsid !== "" ? wifiNetworks : null)
    if (!Model.wifiRowsEqual(wifiNetworks, sorted)) {
      var selected = wifiNetworks[selectedIndex]
      cursorSsid = selected ? selected.ssid : null
      wifiNetworks = sorted
    }
    wifiStationAvailable = !!wifiDevice
    if (!scanRestart.running) scanning = false
  }

  function wifiSectionTitle(index) {
    return Model.wifiSectionTitle(wifiNetworks, index)
  }

  function wifiIconFor(strength) {
    return Model.wifiIconFor(strength)
  }

  function updateDns(raw) {
    var value = String(raw || "").trim().split("\n")[0].trim()
    dnsProvider = value || "DHCP"
  }

  function updateBand(raw) {
    var status = Model.parseBandStatus(raw)

    // Mid-reconnect there is no connected station, so the command reports
    // nothing. Publishing that would empty the option list and unmount the
    // section on every toggle -- same guard as updateDetails.
    if (bandBusy && status.available.length === 0) return

    bandCurrent = status.band
    bandSelected = status.selected
    bandAvailable = status.available
  }

  // Pinning a band reassociates, but the panel deliberately stays open: the
  // reconnect is the thing you want to watch, and the details rows above
  // report it as it happens.
  function setBand(band) {
    if (!band || actionProc.running) return

    root.pendingBand = band
    actionProc.command = ["omarchy-network-band", band]
    actionProc.running = true
  }

  // The speed test is its own panel plugin (omarchy.speedtest) so a
  // replacement design can take it over; summon() routes to whichever
  // implementation is enabled. The payload names the connection when this
  // panel knows it; the plugin looks it up itself otherwise.
  function summonSpeedTest() {
    controller.hide()
    cancelPasswordPrompt()
    var connection = ""
    if (root.isVpnRoute) connection = "VPN"
    else if (info.type === "wifi") connection = info.ssid || "Wi-Fi"
    else if (info.type === "ethernet") connection = "Ethernet"
    bar.shell.summon("omarchy.speedtest", connection ? JSON.stringify({ connection: connection }) : "{}")
  }

  function dnsCommand(provider) {
    var command = "omarchy-dns"
    if (provider) command += " " + Util.shellQuote(provider)
    return command
  }

  function setDns(provider) {
    if (!root.bar || !provider || actionProc.running) return

    if (provider === "Custom") {
      var launcher = "omarchy-launch-floating-terminal-with-presentation"
      root.bar.run(launcher + " " + Util.shellQuote(root.dnsCommand(provider)))
      root.close()
      return
    }

    root.pendingDnsProvider = provider
    actionProc.command = ["omarchy-dns", provider]
    actionProc.running = true
    root.close()
  }

  function requiresCredentials(security) {
    return Model.requiresCredentials(security, WifiSecurityType.Open, WifiSecurityType.Owe)
  }

  function openPasswordPrompt(ssid) {
    if (passwordSsid !== ssid) {
      passwordText = ""
      identityText = ""
      caMode = "system"
      caFilePath = ""
      domainText = ""
    }
    passwordSsid = ssid
  }

  function networkForSsid(ssid) {
    var networks = wifiNetworkObjects || []
    for (var i = 0; i < networks.length; i++) {
      if (networks[i] && networks[i].name === ssid) return networks[i]
    }
    return null
  }

  function wifiIndexForSsid(ssid) {
    for (var i = 0; i < wifiNetworks.length; i++) {
      if (wifiNetworks[i] && wifiNetworks[i].ssid === ssid) return i
    }
    return -1
  }

  function runNetworkAction(kind, network, callback) {
    if (actionKind !== "" || !network) return
    var ssid = network.name || ""
    actionSsid = ssid
    actionKind = kind
    actionIface = adapterIface(deviceOfNetwork(network)) || selectedIface
    actionNetwork = network
    if (kind === "connect" && actionIface !== "") {
      // An explicit connect is the one moment an adapter may come up: undo
      // the autoconnect suppression a merely-viewed adapter was under so the
      // profile also auto-reconnects afterwards.
      setAutoconnect(actionIface, true)
      if (actionIface === suppressedAutoconnectIface) suppressedAutoconnectIface = ""
    }
    failureSsid = ""
    failureReason = ""
    failureIface = ""
    callback(network)
    // Safety net: if onExited never fires (process death, signal handler
    // throws, etc.), clear the busy state so the row doesn't get stuck on
    // "Connecting…" / "Disconnecting…" forever.
    actionTimeout.restart()
  }

  // Viewing an adapter in the dropdown is not a request to use it: enabling
  // its scanner makes NetworkManager notice the saved networks on that radio
  // and autoconnect it — the "switch" must only happen on an explicit
  // connect. Autoconnect is therefore suppressed only for the *currently
  // viewed* idle adapter, and restored the moment it stops qualifying:
  // selection moves away, the panel closes, the adapter comes up by any
  // means (nmcli/nmtui connects work regardless — the flag only gates
  // automatic activation), or the plugin is destroyed.
  // Gated on `opened` (at boot wifiDevice resolves before it has connected,
  // and suppressing then would block the normal autoconnect entirely) and on
  // 2+ radios (a single idle radio keeps stock behavior — its panel-triggered
  // scan autoconnecting is the only join path it has).
  function suppressAutoconnectForIdleSelection() {
    var want = ""
    if (opened && wifiDevices.length >= 2 && wifiDevice && !wifiDevice.connected)
      want = adapterIface(wifiDevice)
    if (suppressedAutoconnectIface === want) return
    if (suppressedAutoconnectIface !== "")
      setAutoconnect(suppressedAutoconnectIface, true)
    suppressedAutoconnectIface = want
    if (want !== "")
      setAutoconnect(want, false)
  }

  function setAutoconnect(iface, enabled) {
    // NetworkDevice.autoconnect maps to NetworkManager's device Autoconnect
    // flag — same effect as `nmcli device set <iface> autoconnect`, but a
    // direct in-process write instead of a spawned nmcli (which lands ~100ms+
    // late, after the first panel-triggered scan has already run).
    var devices = wifiDevices || []
    for (var i = 0; i < devices.length; i++) {
      if (devices[i] && adapterIface(devices[i]) === iface) {
        devices[i].autoconnect = enabled
        return
      }
    }
  }

  // Which radio owns this WifiNetwork. Actions resolve their iface off the
  // object itself rather than the dropdown, so the global disconnect()
  // fallback (activeWifiNetwork can live on the other adapter) still binds
  // to the right radio.
  function deviceOfNetwork(network) {
    var devices = wifiDevices || []
    for (var i = 0; i < devices.length; i++) {
      var nets = devices[i] && devices[i].networks ? devices[i].networks.values : []
      if (nets.indexOf(network) >= 0) return devices[i]
    }
    return wifiDevice
  }

  // Single-adapter policy: only the newly connected radio stays up.
  // After a connect succeeds, every other Wi-Fi radio that is actually live
  // gets dropped — the connected network object first (fast-path), then
  // `nmcli device disconnect` for radios whose scan list is empty (the
  // scanner only runs on the selected adapter, so the dev.connected flag is
  // what really decides).
  // Careful: `nmcli device disconnect` marks the device as manually
  // disconnected, which blocks its autoconnect until a manual reconnect.
  // Firing it at an already-idle radio would silently poison that radio's
  // autoconnect on every connect, so it is gated on dev.connected.
  function disconnectOtherWifiAdapters(exceptIface) {
    var keep = exceptIface || selectedIface
    var devices = wifiDevices || []
    for (var i = 0; i < devices.length; i++) {
      var dev = devices[i]
      if (!dev) continue
      var iface = adapterIface(dev)
      if (!iface || iface === keep) continue
      var nets = (dev.networks) ? dev.networks.values : []
      for (var j = 0; j < nets.length; j++) {
        if (nets[j] && nets[j].connected) {
          nets[j].disconnect()
          break
        }
      }
      if (dev.connected) Quickshell.execDetached(["nmcli", "device", "disconnect", iface])
    }
  }

  function clearNetworkAction() {
    actionTimeout.stop()
    var wasConnect = actionKind === "connect"
    var keepIface = actionIface || selectedIface
    if (wasConnect) passwordSsid = ""
    failureSsid = ""
    failureReason = ""
    actionSsid = ""
    actionKind = ""
    actionIface = ""
    actionNetwork = null
    if (wasConnect) disconnectOtherWifiAdapters(keepIface)
    refresh()
  }

  function failNetworkAction(network, reason) {
    if (!network || actionKind === "" || actionSsid !== (network.name || "")) return
    // A same-named network on the adapter currently being viewed must not
    // fail an action running on another radio — same gate as
    // checkActionCompletion.
    if (network !== actionNetwork && actionIface !== "" && actionIface !== selectedIface) return
    actionTimeout.stop()
    failureSsid = actionSsid
    failureReason = networkFailureReason(reason, requiresCredentials(network.security))
    failureIface = actionIface
    actionSsid = ""
    actionKind = ""
    actionIface = ""
    actionNetwork = null
    refresh()
  }

  function networkFailureReason(reason, needsCredentials) {
    return Model.networkFailureReason(reason, needsCredentials, connectionFailReasons)
  }

  function shouldRepromptPassphrase(reason, needsCredentials) {
    return Model.shouldRepromptPassphrase(reason, needsCredentials, connectionFailReasons)
  }

  function checkActionCompletion(network) {
    if (!network || actionKind === "" || actionSsid !== (network.name || "")) return
    // Row delegates only ever carry the selected adapter's networks, so while
    // the dropdown views another radio a same-named network here is a
    // different connection — it must not complete the action (or prematurely
    // trigger the other-adapter disconnect for it). The tracked actionNetwork
    // itself always passes, whatever adapter it lives on.
    if (network !== actionNetwork && actionIface !== "" && actionIface !== selectedIface) return
    if (actionKind === "connect" && network.connected) clearNetworkAction()
    else if (actionKind === "disconnect" && !network.connected && !network.stateChanging) clearNetworkAction()
    else if (actionKind === "forget" && !network.known && !network.stateChanging) clearNetworkAction()
  }

  function connectDirectly(ssid) {
    runNetworkAction("connect", networkForSsid(ssid), function(network) { network.connect() })
  }

  function connectWithPassphrase(ssid, passphrase) {
    runNetworkAction("connect", networkForSsid(ssid), function(network) { network.connectWithPsk(passphrase) })
  }

  function connectEnterprise(ssid, identity, passphrase, caMode, caFile, domain) {
    runNetworkAction("connect", networkForSsid(ssid), function(network) {
      enterpriseConnect.secret = passphrase
      enterpriseConnect.command = ["bash", "-c", Model.enterpriseConnectScript, "nmcli-eap", ssid, identity, caMode, caFile, domain]
      enterpriseConnect.running = true
    })
  }

  // Creates and activates the 802.1X profile (see Model.enterpriseConnectScript).
  // The password goes over stdin, never argv.
  Process {
    id: enterpriseConnect
    property string secret: ""
    stdinEnabled: true
    onStarted: {
      write(secret + "\n")
      secret = ""
    }
    // The script cleans up its profile and exits nonzero on pre-auth failures
    // (missing domain, unreadable CA file, nmcli syntax errors) without any
    // NetworkManager signal — fail the row fast instead of hanging the full
    // 30s actionTimeout. A nonzero exit after the network still connected is
    // not a failure.
    onExited: function(exitCode) {
      if (exitCode !== 0 && root.actionKind === "connect"
          && root.actionNetwork && !root.actionNetwork.connected) {
        root.failNetworkAction(root.actionNetwork, ConnectionFailReason.WifiClientFailed)
      }
    }
  }

  function openCaFilePicker() { caFileDialog.open() }

  // CA certificate picker backing the enterprise prompt's "CA file" mode.
  FileDialog {
    id: caFileDialog
    title: "Select CA certificate"
    nameFilters: ["Certificates (*.pem *.crt *.cer *.der)", "All files (*)"]
    onAccepted: {
      // selectedFile is a percent-encoded file:// URL; decodeURIComponent
      // throws on a malformed sequence, so keep the raw path as fallback.
      var path = String(selectedFile).replace(/^file:\/\//, "")
      try { path = decodeURIComponent(path) } catch (e) {}
      root.caFilePath = path
    }
  }

  function disconnect(network) {
    runNetworkAction("disconnect", network || activeWifiNetwork, function(net) { net.disconnect() })
  }

  // Disconnect from a row's SSID. Rows are primitive snapshots that can outlive
  // their WifiNetwork, and disconnect()'s null fallback targets whatever is
  // connected now, so a stale row must do nothing rather than hit an unrelated
  // network. Callers that mean "drop the current connection" call disconnect().
  function disconnectRow(ssid) {
    var network = networkForSsid(ssid)
    if (network) disconnect(network)
  }

  function forget(net) {
    runNetworkAction("forget", net ? networkForSsid(net.ssid) : null, function(network) { network.forget() })
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Component.onCompleted: syncWifiNetworks()

  // Pulls everything we want about the active route's interface in one shot.
  Process {
    id: detailsProc
    command: ["omarchy-network-status", "--verbose"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.updateDetails(text)
    }
  }

  Timer {
    id: scanRestart
    interval: 100
    repeat: false
    onTriggered: {
      if (root.opened && root.wifiDevice) {
        root.setScannerEnabled(true)
        scanDone.start()
      }
    }
  }

  Timer {
    id: scanDone
    interval: 1500
    repeat: false
    onTriggered: {
      root.scanning = false
      root.syncWifiNetworks()
    }
  }

  Timer {
    id: networksSyncDebounce
    interval: 120
    repeat: false
    onTriggered: root.syncWifiNetworks()
  }

  Process {
    id: dnsProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.updateDns(text)
    }
  }

  Process {
    id: bandProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.updateBand(text)
    }
  }

  // Slower than detailsPoll on purpose: this shells out to nmcli several times,
  // and band availability only moves when a scan turns up a new BSSID.
  Timer {
    id: bandPoll
    interval: 15000
    repeat: true
    running: root.opened && (root.kind === "wifi" || root.bandBusy)
    onTriggered: {
      if (bandProc.running) return
      bandProc.command = ["omarchy-network-band"]
      bandProc.running = true
    }
  }

  // Action runner for DNS provider changes. Wi-Fi actions use the
  // Quickshell.Networking NetworkManager backend directly.
  Process {
    id: actionProc
    stdout: StdioCollector { id: actionStdout; waitForEnd: true }
    stderr: StdioCollector { id: actionStderr; waitForEnd: true }
    onExited: function(exitCode) {
      if (root.pendingDnsProvider !== "") {
        if (exitCode === 0) root.dnsProvider = root.pendingDnsProvider
        root.pendingDnsProvider = ""
      }
      if (root.pendingBand !== "") {
        // A refused or reverted pin leaves bandSelected alone, so the pills
        // keep showing what is actually in force rather than what was asked.
        if (exitCode === 0) root.bandSelected = root.pendingBand
        root.pendingBand = ""
        // The panel stayed open through the reconnect, so pull fresh state now
        // instead of leaving stale readings until the next poll tick.
        root.refresh()
      }
    }
  }

  // Poll details while the panel is open so the IP/route header catches up
  // as soon as NetworkManager finishes activating a connection.
  Timer {
    id: detailsPoll
    interval: 2000
    repeat: true
    running: root.opened
    onTriggered: if (!detailsProc.running) detailsProc.running = true
  }

  Timer {
    id: connectionPhraseTimer
    interval: 2800
    running: root.opened && (root.isVpnRoute || root.info.type === "ethernet" || (root.info.type === "wifi" && root.canDisconnect))
    repeat: true
    onTriggered: connectionPhraseSwap.restart()
  }

  SequentialAnimation {
    id: connectionPhraseSwap
    PropertyAnimation {
      target: panel.loadedContent ? panel.loadedContent.heroMeta : null; property: "opacity"
      to: 0.0; duration: Style.duration(150); easing.type: Easing.OutCubic
    }
    ScriptAction {
      script: root.connectionPhraseIndex = (root.connectionPhraseIndex + 1) % root.connectionPhrases.length
    }
    PropertyAnimation {
      target: panel.loadedContent ? panel.loadedContent.heroMeta : null; property: "opacity"
      to: 1.0; duration: Style.duration(200); easing.type: Easing.OutCubic
    }
  }

  Connections {
    target: root
    function onInfoChanged() {
      if (!(root.isVpnRoute || root.info.type === "ethernet" || (root.info.type === "wifi" && root.canDisconnect))) {
        connectionPhraseSwap.stop()
        if (panel.loadedContent) panel.loadedContent.heroMeta.opacity = 1.0
      }
    }
  }

  Timer {
    id: actionTimeout
    // Must outlast NetworkManager's 25s supplicant timeout: a wrong saved
    // PSK fails with WifiAuthTimeout at ~25s, and that failure has to land
    // while the action is still tracked to show "Wrong password" and reopen
    // the passphrase prompt.
    interval: 30000
    repeat: false
    onTriggered: {
      if (!root.actionKind) return
      var reason
      if (root.actionKind === "connect") reason = "Timed out connecting"
      else if (root.actionKind === "disconnect") reason = "Timed out disconnecting"
      else reason = "Timed out forgetting"
      root.failureSsid = root.actionSsid
      root.failureReason = reason
      root.failureIface = root.actionIface
      root.actionSsid = ""
      root.actionKind = ""
      root.actionIface = ""
      root.actionNetwork = null
      root.refresh()
    }
  }

  // Watches the action's own network object directly. Row delegates only
  // exist for the adapter shown in the dropdown, so without this a connect
  // that outlives an adapter switch would run with nobody watching —
  // completion, failure and the single-adapter cleanup all depend on these
  // signals landing.
  Connections {
    target: root.actionNetwork
    function onConnectionFailed(reason) {
      var net = root.actionNetwork
      // Capture before failNetworkAction clears the action state: only
      // reprompt when this was OUR connect, and only while its adapter is
      // still the one being viewed (the prompt lives inside a visible row).
      var ours = net && root.actionKind === "connect" && root.actionSsid === (net.name || "")
      var onActionAdapter = root.actionIface === root.selectedIface
      root.failNetworkAction(net, reason)
      if (ours && onActionAdapter
          && root.shouldRepromptPassphrase(reason, root.requiresCredentials(net.security))) {
        root.openPasswordPrompt(net.name || "")
      }
    }
    function onConnectedChanged() { root.checkActionCompletion(root.actionNetwork) }
    function onKnownChanged() { root.checkActionCompletion(root.actionNetwork) }
    function onStateChangingChanged() { root.checkActionCompletion(root.actionNetwork) }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.icon

    onPressed: function(b) {
      if (root.opened) root.close()
      // open() is enough: onOpenedChanged runs refresh(true), which defers the
      // PHY scan past the first frame. The bare refresh() that used to follow
      // took the no-scan branch and set scannerEnabled synchronously, undoing
      // that deferral and stalling the open on NetworkManager's AP flood.
      else root.open()
    }
  }

  // Keyboard-driven popup anchored to the bar widget icon. The shared
  // KeyboardPanel handles the layer-shell PanelWindow scaffolding
  // (focus priming on open, screen binding, anchored-to-icon positioning,
  // outside-click via an overlay MouseArea + Region mask that lets the bar
  // remain clickable, fade animation, popout coordination). What stays
  // here is the wifi-specific UI inside.
  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    // Catches all unhandled keys for keyboard navigation. AfterItem priority
    // lets the passphrase TextField (a child via focus chain) get its keys
    // first; only events the focused subtree ignores bubble back here.
    content: PanelKeyCatcher {
      id: keyCatcher
      property alias heroMeta: heroMeta
      implicitHeight: column.implicitHeight
      anchors.fill: parent
      // Freeze the cursor model while the inline password prompt is open;
      // the TextField inside owns input until Esc/Enter/Cancel. The adapter
      // dropdown owns keys while its popup is open — without this, j/k move
      // the wifi cursor and Enter/Space activate the highlighted row behind
      // the popup.
      blocked: root.passwordSsid !== "" || adapterBox.popupOpen

      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) {
          root.cursorActive = true
          if (dy >= 0) return
        }
        if (dy !== 0) {
          // Vertical order is header ⇄ band ⇄ DNS ⇄ wifi, with the band section
          // dropping out of the chain entirely when it isn't on screen.
          if (root.focusSection === "header") {
            if (dy > 0) {
              if (root.canSelectBand) {
                root.focusSection = "band"
                root.bandAutoFocused = true
              } else {
                root.focusSection = "dns"
              }
            }
          } else if (root.focusSection === "band") {
            // Automatic on the header line, then the pills -- which collapse
            // away under Automatic, leaving a single row to walk.
            if (dy < 0) {
              if (!root.bandAutoFocused) {
                root.bandAutoFocused = true
              } else if (root.headerActionCount > 0) {
                root.focusSection = "header"
                root.headerIndex = 0
              }
            } else if (root.bandAutoFocused && root.bandPillsVisible) {
              root.bandAutoFocused = false
            } else {
              root.focusSection = "dns"
            }
          } else if (root.focusSection === "dns") {
            // k from DNS moves up into the band section when it's on screen,
            // then the disconnect button; otherwise stays put. j drops into the
            // wifi list if there's anywhere to land.
            if (dy < 0) {
              if (root.canSelectBand) {
                root.focusSection = "band"
                root.bandAutoFocused = !root.bandPillsVisible
              } else if (root.headerActionCount > 0) {
                root.focusSection = "header"
                root.headerIndex = 0
              }
            } else if (root.wifiNetworks.length > 0) {
              root.focusSection = "wifi"
              if (root.selectedIndex < 0) root.selectedIndex = 0
            }
          } else {  // wifi
            // k from the top row escapes back up to the DNS row rather than
            // wrapping around to the bottom of the list.
            if (dy < 0 && root.selectedIndex <= 0) {
              root.focusSection = "dns"
              root.wifiActionFocused = false
            }
            else root.selectByDelta(dy)
          }
        }
        if (dx !== 0) {
          if (root.focusSection === "header") root.selectHeaderByDelta(dx)
          else if (root.focusSection === "band") { if (!root.bandAutoFocused) root.selectBandByDelta(dx) }
          else if (root.focusSection === "dns") root.selectDnsByDelta(dx)
          else if (root.focusSection === "wifi") root.selectWifiActionByDelta(dx)
        }
      }
      onActivateRequested: {
        if (root.cursorActive) {
          if (root.focusSection === "header") root.activateHeader()
          else if (root.focusSection === "band") root.activateBand()
          else if (root.focusSection === "dns") root.activateDns()
          else root.activateSelected()
        }
      }
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "r" || t === "R") root.refresh()
        else if (t === "w" || t === "W") root.toggleNetwork()
      }

    Column {
      id: column
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      spacing: Style.space(12)

      // ---------- Hero: network icon · SSID + state · actions ----------
      Item {
        width: parent.width
        implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, heroActions.implicitHeight)

        // Status only — the switch owns toggling, mouse and keyboard alike.
        Text {
          id: heroIcon
          textFormat: Text.PlainText
          text: root.icon
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.display
          opacity: root.networkManagerAvailable ? 1.0 : 0.5
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
        }

        // Sharing belongs to the connected-network hero rather than the scan
        // result row. The radio switch remains beside it as the other hero action.
        RowLayout {
          id: heroActions
          spacing: Style.space(8)
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter

          Button {
            id: qrAction
            visible: root.canShareWifi
            iconText: "󰐲"
            tooltipText: "Show QR code"
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
            iconSize: Style.font.subtitle * 1.5
            horizontalPadding: Style.space(5)
            verticalPadding: Style.space(2)
            hasCursor: root.qrHeaderHasCursor
            Layout.alignment: Qt.AlignVCenter
            onHovered: function(on) { if (on) root.setHeaderCursor(root.qrHeaderIndex) }
            onClicked: root.summonWifiQr()
          }

          Button {
            id: speedAction
            visible: root.canRunSpeedTest
            iconText: "󰓅"
            tooltipText: "Run a speed test"
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
            iconSize: Style.font.subtitle * 1.5
            horizontalPadding: Style.space(5)
            verticalPadding: Style.space(2)
            hasCursor: root.speedHeaderHasCursor
            Layout.alignment: Qt.AlignVCenter
            onHovered: function(on) { if (on) root.setHeaderCursor(root.speedHeaderIndex) }
            onClicked: root.summonSpeedTest()
          }

          ToggleSwitch {
            id: powerSwitch
            visible: root.canToggleWifi
            checked: Networking.wifiEnabled
            hasCursor: root.toggleHeaderHasCursor
            foreground: root.bar.foreground
            Layout.alignment: Qt.AlignVCenter
            onHovered: function(on) { if (on) root.setHeaderCursor(root.toggleHeaderIndex) }
            onToggled: root.toggleNetwork()

            PanelToolTip {
              visible: powerSwitch.containsMouse
              text: root.toggleHint
              fontFamily: root.bar.fontFamily
            }
          }
        }

        Column {
          id: heroLabels
          anchors.left: heroIcon.right
          anchors.leftMargin: Style.space(14)
          anchors.right: parent.right
          anchors.rightMargin: heroActions.width > 0 ? heroActions.width + Style.space(12) : 0
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)

          // Link detail rides inline after the name — "Ethernet (2.5gbit)" —
          // rather than in a pill, which crowded the on/off switch.
          Text {
            id: heroSsid
            textFormat: Text.PlainText
            width: parent.width

            readonly property string title: {
              if (root.isVpnRoute) {
                if (root.activeWifiNetwork && root.activeWifiNetwork.name) return root.activeWifiNetwork.name + " (VPN)"
                return "VPN"
              }
              if (root.info.type === "wifi") return root.info.ssid || "Wi-Fi"
              if (root.info.type === "ethernet") return "Ethernet"
              return root.info.iface || (root.kind === "disconnected" ? "Disconnected" : "No connection")
            }
            readonly property string detail: root.headerDetail()

            text: heroSsid.detail !== "" ? heroSsid.title + " (" + heroSsid.detail + ")" : heroSsid.title
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.title
            font.bold: true
            elide: Text.ElideRight
          }

          Text {
            id: heroMeta
            textFormat: Text.PlainText
            width: parent.width
            text: {
              if (root.isVpnRoute) return root.connectionPhrase.toUpperCase()
              if (root.info.type === "wifi") {
                if (root.canDisconnect) return root.connectionPhrase.toUpperCase()
                if (root.kind === "disconnected") return "NOT CONNECTED"
                return ""
              }
              if (root.info.type === "ethernet") return root.connectionPhrase.toUpperCase()
              if (root.kind === "disconnected") return "NOT CONNECTED"
              return ""
            }
            visible: text !== ""
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            font.letterSpacing: 1.2
            elide: Text.ElideRight
          }
        }

      }

      // Adapter switcher under the header (Wi-Fi / Wi-Fi 2…). Only shows
      // when more than one Wi-Fi radio is present.
      Dropdown {
        id: adapterBox
        visible: root.wifiDevices.length > 1
        width: parent.width
        showLabel: false
        foreground: root.bar.foreground
        fontFamily: root.bar.fontFamily
        options: root.adapterNames
        value: root.adapterNames[Math.max(0, Math.min(root.adapterIndex, root.adapterNames.length - 1))] || ""
        onChanged: function(v) {
          var idx = root.adapterNames.indexOf(v)
          if (idx >= 0 && idx !== root.adapterIndex) {
            root.adapterIndex = idx
          }
          // selectCurrent() assigns `value` imperatively, which destroys the
          // binding above — the label would freeze on the last pick while
          // adapterIndex snaps back to the connected radio on reopen. Reattach
          // so programmatic selection changes always stay visible.
          adapterBox.value = Qt.binding(function() {
            return root.adapterNames[Math.max(0, Math.min(root.adapterIndex, root.adapterNames.length - 1))] || ""
          })
        }
      }

      // Connection details: transfer metrics first, then IP/Gateway.
      Column {
        visible: root.routeIface !== ""
        width: parent.width
        spacing: Style.spacing.labelGap

        GridLayout {
          width: parent.width
          columns: 4
          columnSpacing: Style.space(20)
          rowSpacing: Style.spacing.labelGap

          // Always mounted: these two used to appear a beat after the panel
          // opened, once the first probe returned, shoving everything below
          // them down. They now hold their place and read "--" until there is
          // a sample — or when the dropdown views the idle radio while the
          // default route is Wi-Fi on the other adapter.
          InfoLabel { text: "Ping" }
          DetailValue {
            text: root.statsForSelected ? root.formatPingLatency(root.internetPingLatency) : "--"
            color: (root.statsForSelected && root.internetPingPacketLoss > 0) ? root.bar.urgent : root.bar.foreground
          }
          InfoLabel { text: "Packet Loss" }
          DetailValue {
            text: root.statsForSelected ? root.formatPacketLoss(root.internetPingPacketLoss) : "--"
            color: (root.statsForSelected && root.internetPingPacketLoss > 0) ? root.bar.urgent : root.bar.foreground
          }

          InfoLabel { text: "Receiving" }
          DetailValue { text: (root.statsForSelected && root.hasTransferStats) ? root.formatRate(root.downloadRate) : "--" }
          InfoLabel { text: "Sending" }
          DetailValue { text: (root.statsForSelected && root.hasTransferStats) ? root.formatRate(root.uploadRate) : "--" }

          InfoLabel { text: "Downloaded" }
          DetailValue { text: (root.statsForSelected && root.hasTransferStats) ? root.formatBytes(parseFloat(root.info.rx_bytes || "0")) : "--" }
          InfoLabel { text: "Uploaded" }
          DetailValue { text: (root.statsForSelected && root.hasTransferStats) ? root.formatBytes(parseFloat(root.info.tx_bytes || "0")) : "--" }

          InfoLabel { text: "IP Address" }
          DetailValue {
            text: root.statsForSelected ? (root.info.ip || "--") : "--"
            copyable: root.statsForSelected && !!root.info.ip
            tooltipText: "Copy IP"
          }
          InfoLabel { text: "Gateway" }
          DetailValue {
            text: root.statsForSelected ? (root.info.gateway || "--") : "--"
            copyable: root.statsForSelected && !!root.info.gateway
            tooltipText: "Copy gateway"
          }
        }
      }

      // Wi-Fi band selection. Only on Wi-Fi, and only when the network answers
      // on more than one band -- a single-band AP has nothing to toggle.
      PanelSeparator {
        visible: root.canSelectBand
        foreground: root.bar.foreground
      }

      Column {
        visible: root.canSelectBand
        width: parent.width
        spacing: Style.space(10)

        // "Automatic" rides on the header line rather than under the pills: it
        // qualifies the whole row, and at header scale it reads as a modifier
        // instead of competing with the band choices for attention.
        Item {
          width: parent.width
          implicitHeight: Math.max(bandHeader.implicitHeight, bandAutoRow.implicitHeight)

          PanelSectionHeader {
            id: bandHeader
            text: root.bandSectionTitle
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }

          Row {
            id: bandAutoRow
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(6)

            PanelSectionHeader {
              id: bandAutoLabel
              text: "AUTOMATIC"
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
              anchors.verticalCenter: parent.verticalCenter
            }

            // Sized off the label rather than the theme's control height so it
            // reads as part of the header, and centred on the label's *glyphs*:
            // PanelSectionHeader carries topPadding to protect Nerd Font
            // overshoot, which pushes its text below its own box centre, so a
            // plain verticalCenter would sit the switch visibly high.
            ToggleSwitch {
              id: bandAutoSwitch
              trackHeight: Math.round(bandAutoLabel.font.pixelSize * 1.2)
              cursorPad: Style.space(3)
              anchors.verticalCenter: bandAutoLabel.verticalCenter
              anchors.verticalCenterOffset: Math.round(bandAutoLabel.topPadding / 2)
              checked: !root.bandPinned
              busy: root.bandBusy
              hasCursor: root.cursorActive && root.focusSection === "band" && root.bandAutoFocused
              foreground: root.bar.foreground
              onToggled: root.toggleBandAuto()

              onHovered: function(isHovered) {
                if (!isHovered) return
                root.cursorActive = true
                root.focusSection = "band"
                root.bandAutoFocused = true
              }

              PanelToolTip {
                visible: bandAutoSwitch.containsMouse
                text: root.bandPinned
                  ? "Let Wi-Fi pick the band"
                  : "Stay on " + root.bandLabel(root.bandCurrent)
                fontFamily: root.bar.fontFamily
              }
            }
          }
        }

        // Collapsing container: the pills animate their height so toggling
        // Automatic slides the sections below into place instead of snapping.
        // `visible` only drops at a real zero, which keeps the row rendered for
        // the whole animation and takes it out of the Column's spacing once
        // it's actually gone.
        Item {
          id: bandPillsClip
          width: parent.width
          clip: true
          visible: height > 0
          height: root.bandPillsVisible ? bandRow.implicitHeight : 0
          opacity: root.bandPillsVisible ? 1 : 0

          Behavior on height {
            NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic }
          }
          Behavior on opacity {
            NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic }
          }

          Row {
            id: bandRow
            width: parent.width
            spacing: Style.space(6)

            readonly property int count: Math.max(1, root.bandAvailable.length)
            readonly property real cellWidth: (width - spacing * (count - 1)) / count

            // Wrapper takes modelData/index from the Repeater's delegate
            // context, which doesn't bind into nested `component` declarations,
            // and passes them down explicitly -- same shape as the network
            // list delegate.
            Repeater {
              model: root.bandAvailable

              delegate: Item {
                required property var modelData
                required property int index
                width: bandRow.cellWidth
                height: bandPill.implicitHeight

                BandPill {
                  id: bandPill
                  band: modelData
                  slot: index
                  width: parent.width
                }
              }
            }
          }
        }

      }

      // DNS provider selection.
      PanelSeparator {
        foreground: root.bar.foreground
      }

      Column {
        width: parent.width
        spacing: Style.space(10)

        PanelSectionHeader {
          text: "DNS PROVIDER"
          foreground: root.bar.foreground
          fontFamily: root.bar.fontFamily
        }

        Row {
          id: dnsRow
          width: parent.width
          spacing: Style.space(6)

          readonly property int count: 4
          readonly property real cellWidth: (width - spacing * (count - 1)) / count

          DnsProviderPill {
            provider: "DHCP"
            index: 0
            tooltipText: "Use DNS from DHCP"
            width: dnsRow.cellWidth
            onClicked: root.setDns(provider)
          }

          DnsProviderPill {
            provider: "Cloudflare"
            index: 1
            tooltipText: "Set DNS to Cloudflare"
            width: dnsRow.cellWidth
            onClicked: root.setDns(provider)
          }

          DnsProviderPill {
            provider: "Google"
            index: 2
            tooltipText: "Set DNS to Google"
            width: dnsRow.cellWidth
            onClicked: root.setDns(provider)
          }

          DnsProviderPill {
            provider: "Custom"
            index: 3
            tooltipText: "Set custom DNS servers"
            width: dnsRow.cellWidth
            onClicked: root.setDns(provider)
          }
        }
      }


      // Wi-Fi networks (only if a Wi-Fi station is available).
      PanelSeparator {
        visible: root.wifiStationAvailable
        foreground: root.bar.foreground
      }

      PanelSectionHeader {
        visible: root.wifiStationAvailable && root.scanning
        text: "SCANNING WI-FI…"
        foreground: root.bar.foreground
        fontFamily: root.bar.fontFamily
      }

      // Scrollable network list — cap the height so a busy neighbourhood
      // doesn't push the popup off-screen. ListView (vs Repeater+Column)
      // gives us positionViewAtIndex for free, which is what keeps the
      // keyboard-selected row scrolled into view as j/k walk past the
      // visible window.
      ListView {
        id: networkList
        visible: root.wifiStationAvailable
        width: parent.width
        height: Math.min(contentHeight, Style.space(240))
        spacing: Style.space(4)
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height

        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        model: root.wifiStationAvailable ? root.wifiNetworks : []
        currentIndex: root.selectedIndex
        onCurrentIndexChanged: if (currentIndex >= 0) positionViewAtIndex(currentIndex, ListView.Contain)

        // Wrapper takes the required props from ListView's delegate context
        // (which doesn't bind into nested `component` declarations like
        // NetworkRow) and passes them down explicitly.
        delegate: Item {
          required property var modelData
          required property int index
          readonly property string sectionTitle: root.wifiSectionTitle(index)
          width: ListView.view.width
          height: delegateColumn.implicitHeight

          Column {
            id: delegateColumn
            width: parent.width
            spacing: Style.space(4)
            topPadding: index > 0 && sectionTitle !== "" ? Style.space(8) : 0

            PanelSectionHeader {
              visible: sectionTitle !== ""
              text: sectionTitle
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
            }

            NetworkRow {
              id: row
              width: parent.width
              net: modelData
              index: parent.parent.index
            }
          }
        }
      }
    }
    }
  }

  // One Wi-Fi band pill. `active` (fill) is the band actually in use and
  // `selected` (bold) is the pinned choice; with Automatic on nothing is
  // pinned, so only the live band lights up and the two can no longer read as
  // a contradiction. They land on the same pill once a band is pinned.
  component BandPill: Button {
    id: pill
    required property string band
    required property int slot

    text: root.bandLabel(band)
    tooltipText: root.bandTooltip(band)
    fontSize: Style.font.bodySmall
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    horizontalPadding: Style.spacing.controlPaddingX
    verticalPadding: Style.spacing.controlPaddingY + Style.space(2)
    bordered: true

    active: root.bandCurrent === band
    selected: root.bandEffective === band
    hasCursor: root.cursorActive && root.focusSection === "band"
      && !root.bandAutoFocused && root.bandIndex === slot

    onClicked: root.setBand(band)

    onHovered: function(isHovered) {
      if (!isHovered) return
      root.cursorActive = true
      root.focusSection = "band"
      root.bandIndex = pill.slot
    }
  }

  // One DNS provider pill. The cursor + current visuals come entirely from
  // CursorSurface; this component just binds them to the panel's cursor
  // state and renders the label/tooltip/click target.
  component DnsProviderPill: Button {
    id: pill
    required property string provider
    required property int index

    text: provider
    fontSize: Style.font.bodySmall
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    horizontalPadding: Style.spacing.controlPaddingX
    verticalPadding: Style.spacing.controlPaddingY + Style.space(2)
    bordered: true

    // Map the panel's domain semantics onto Button's structural props:
    // `current DNS` is the pill's `active` fill; the keyboard cursor lights
    // up `hasCursor`.
    active: root.dnsProvider === provider
    hasCursor: root.cursorActive && root.focusSection === "dns" && root.dnsIndex === index

    onHovered: function(isHovered) {
      if (!isHovered) return
      root.cursorActive = true
      root.focusSection = "dns"
      root.dnsIndex = pill.index
    }
  }

  // A single Wi-Fi network entry. Collapses to a one-line pill normally;
  // expands inline to a passphrase prompt when the user picks a network that
  // requires credentials we do not have. Clicking a connected row
  // disconnects.
  component NetworkRow: CursorSurface {
    id: row
    required property var net
    required property int index

    readonly property bool isConnected: net && net.connected
    readonly property bool isKnown: !!(net && net.known)
    readonly property bool requiresCredentials: net ? root.requiresCredentials(net.security) : false
    readonly property bool isEnterprise: net
      ? (net.security === WifiSecurityType.Wpa2Eap || net.security === WifiSecurityType.WpaEap)
      : false
    readonly property bool canForget: root.canForgetNetwork(net)
    readonly property bool isSelected: root.focusSection === "wifi" && root.selectedIndex === index
    readonly property bool forgetFocused: isSelected && root.wifiActionFocused && canForget
    readonly property bool forgetVisible: canForget && (!requiresCredentials || forgetFocused || rightMouse.containsMouse)

    hasCursor: root.cursorActive && isSelected && !root.wifiActionFocused
    // No background for the connected row — state is shown via the
    // right-edge "Connected" text only.
    current: false
    foreground: root.bar.foreground
    fill: root.hoverFill
    currentFill: "transparent"
    // Gate on the matching *Kind/*Reason being non-empty so a hidden-SSID
    // row (ssid == "") doesn't match the "" defaults of actionSsid etc.
    // The iface checks keep a same-named SSID on the other radio from
    // inheriting this adapter's busy/failed badge.
    readonly property bool isBusy: root.actionKind !== "" && root.actionSsid === (net ? net.ssid : "")
      && (root.actionIface === "" || root.actionIface === root.selectedIface)
    readonly property bool isFailed: root.failureReason !== "" && root.failureSsid === (net ? net.ssid : "")
      && (root.failureIface === "" || root.failureIface === root.selectedIface)
    readonly property bool isPasswordOpen: root.passwordSsid !== "" && root.passwordSsid === (net ? net.ssid : "")

    function submitCredentials() {
      if (!net || root.busy || root.passwordText.length === 0) return
      if (!isEnterprise) return root.connectWithPassphrase(net.ssid, root.passwordText)
      if (root.identityText.length === 0) return
      if (root.caMode === "file" && root.caFilePath === "") return
      if (root.caMode === "system" && root.domainText.trim() === "") return
      root.connectEnterprise(net.ssid, root.identityText, root.passwordText, root.caMode, root.caFilePath, root.domainText.trim())
    }

    readonly property string statusText: {
      // The right-edge status text carries Connected / busy state,
      // so the second line only surfaces failures. Collapses to zero height
      // when empty so rows without status keep a tight one-line look.
      if (!net) return ""
      if (isPasswordOpen) return ""
      if (isFailed) return root.failureReason || "Failed"
      return ""
    }

    readonly property color statusColor: {
      if (isFailed) return root.bar.urgent
      if (isBusy) return root.bar.foreground
      if (isConnected) return root.bar.foreground
      return Qt.darker(root.bar.foreground, 1.5)
    }

    implicitHeight: rowBody.implicitHeight + (passwordPanelLoader.active && passwordPanelLoader.item ? passwordPanelLoader.item.implicitHeight + Style.spacing.md : 0)

    MouseArea {
      id: rowMouse
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      height: rowBody.implicitHeight
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton
      cursorShape: Qt.PointingHandCursor
      enabled: !root.busy

      // Move the cursor here when the mouse enters; mouse leaving doesn't
      // clear it (so the cursor stays where the mouse last was and
      // subsequent j/k pick up from this row).
      onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = "wifi"; root.selectedIndex = row.index; root.wifiActionFocused = false }

      onClicked: {
        if (!row.net) return
        // Resync cursor in case keyboard nav moved it away while the mouse
        // stayed parked on this row — the click target is unambiguously here.
        root.cursorActive = true
        root.focusSection = "wifi"
        root.selectedIndex = row.index
        root.wifiActionFocused = false
        if (row.isConnected) {
          root.disconnectRow(row.net.ssid)
          return
        }
        if (row.requiresCredentials && !row.isKnown) {
          root.openPasswordPrompt(row.net.ssid)
          return
        }
        root.connectDirectly(row.net.ssid)
      }
    }

    Item {
      id: rowBody
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      implicitHeight: Math.max(networkIcon.implicitHeight, networkInfo.implicitHeight, rightAction.implicitHeight, statusPill.implicitHeight) + Style.spacing.rowPaddingX

      Text {
        id: networkIcon
        textFormat: Text.PlainText
        text: row.net ? root.wifiIconFor(row.net.signal) : ""
        color: row.statusColor
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.title
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
      }

      // Status text action: plain clickable text, NO button / pill / box.
      // No background, no border, ever — just label. Only shows for the
      // connected network plus busy / failed states; idle networks show
      // no Connect text (click the row to connect).
      Item {
        id: statusPill
        // Only the active / busy / failed row gets status text.
        // Idle networks stay clean — no "Connect" label.
        visible: !row.isPasswordOpen && !!row.net
          && (row.isConnected || row.isBusy || row.isFailed)
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        width: Math.max(pillLabel.implicitWidth, Style.space(48))
        height: Math.max(pillLabel.implicitHeight, Style.space(22))
        implicitWidth: width
        implicitHeight: height

        readonly property string pillText: {
          if (row.isBusy && root.actionKind === "connect") return "Connecting…"
          if (row.isBusy && root.actionKind === "disconnect") return "Disconnecting…"
          if (row.isBusy && root.actionKind === "forget") return "Working…"
          if (row.isFailed) return "Retry"
          if (row.isConnected) return "Connected"
          return ""
        }
        readonly property bool hot: pillMouse.containsMouse || (root.cursorActive && row.isSelected && !root.wifiActionFocused)

        Text {
          id: pillLabel
          anchors.centerIn: parent
          textFormat: Text.PlainText
          text: statusPill.pillText
          color: {
            if (row.isFailed) return root.bar.urgent
            if (row.isConnected) return root.bar.foreground
            return Qt.darker(root.bar.foreground, 1.25)
          }
          opacity: statusPill.hot && !row.isConnected && !row.isFailed ? 1.0 : (row.isConnected || row.isFailed || statusPill.hot ? 1.0 : 0.75)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: row.isConnected || row.isFailed
        }

        MouseArea {
          id: pillMouse
          anchors.fill: parent
          hoverEnabled: true
          acceptedButtons: Qt.LeftButton
          enabled: !root.busy
          cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
          onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = "wifi"; root.selectedIndex = row.index; root.wifiActionFocused = false }
          onClicked: {
            if (!row.net || root.busy) return
            root.cursorActive = true
            root.focusSection = "wifi"
            root.selectedIndex = row.index
            root.wifiActionFocused = false
            if (row.isConnected) { root.disconnectRow(row.net.ssid); return }
            if (row.requiresCredentials && !row.isKnown) { root.openPasswordPrompt(row.net.ssid); return }
            root.connectDirectly(row.net.ssid)
          }
        }

        PanelToolTip {
          visible: pillMouse.containsMouse
          text: row.isConnected ? "Disconnect from this network" : row.isFailed ? (root.failureReason || "Connect to this network") : "Connect to this network"
          fontFamily: root.bar.fontFamily
        }
      }

      // The lock/forget glyph sits left of the status pill when it shows.
      Item {
        id: rightAction
        visible: row.requiresCredentials || row.canForget
        width: Style.space(22)
        implicitHeight: lockIndicator.implicitHeight
        anchors.right: statusPill.visible ? statusPill.left : parent.right
        anchors.rightMargin: statusPill.visible ? Style.space(8) : 0
        anchors.verticalCenter: parent.verticalCenter

        Text {
          id: lockIndicator
          textFormat: Text.PlainText
          visible: row.requiresCredentials || row.forgetVisible
          width: parent.width
          anchors.verticalCenter: parent.verticalCenter
          horizontalAlignment: Text.AlignHCenter
          text: row.forgetVisible ? "󰅙" : "󰌾"
          color: row.forgetVisible ? root.bar.urgent : Qt.darker(root.bar.foreground, 1.4)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.subtitle
        }

        BorderSurface {
          anchors.fill: parent
          visible: row.forgetFocused
          color: Style.hoverFillFor(root.bar.urgent, root.bar.urgent)
          borderSpec: Border.controlSpec("hover-cursor", root.bar.urgent, root.bar.urgent)
          radius: Style.cornerRadius
          z: -1
        }

        MouseArea {
          id: rightMouse
          anchors.fill: parent
          hoverEnabled: true
          acceptedButtons: Qt.LeftButton
          // Forget when the network is known; otherwise the lock opens the
          // passphrase prompt for a secured network we have no credentials for.
          readonly property bool canPrompt: row.requiresCredentials && !row.isKnown && !row.isConnected && !row.isPasswordOpen
          enabled: (row.canForget || canPrompt) && !root.busy
          cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
          onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = "wifi"; root.selectedIndex = row.index; root.wifiActionFocused = row.canForget }
          onClicked: {
            if (!row.net || root.busy) return
            if (row.canForget) { root.forget(row.net); return }
            if (row.requiresCredentials && !row.isKnown && !row.isConnected) root.openPasswordPrompt(row.net.ssid)
          }
        }

        PanelToolTip {
          visible: (rightMouse.containsMouse && rightMouse.enabled) || row.forgetFocused
          text: row.canForget ? "Forget network" : "Enter password"
          fontFamily: root.bar.fontFamily
        }
      }

      Column {
        id: networkInfo
        spacing: Style.space(1)
        anchors.left: networkIcon.right
        anchors.leftMargin: Style.space(10)
        anchors.right: rightAction.visible ? rightAction.left : (statusPill.visible ? statusPill.left : parent.right)
        anchors.rightMargin: (rightAction.visible || statusPill.visible) ? Style.space(8) : 0
        anchors.verticalCenter: parent.verticalCenter

        Text {
          textFormat: Text.PlainText
          text: row.net ? (row.net.ssid || "Hidden") : ""
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
          width: parent.width
        }
        Text {
          textFormat: Text.PlainText
          // Signal strength is conveyed by the wifi-bars icon and the
          // right-edge status text carries Connected / busy state,
          // so the second line only surfaces failures. Collapses to zero
          // height when empty so rows without status keep a tight one-line look.
          text: row.statusText
          visible: row.statusText !== ""
          color: row.statusColor
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
          width: parent.width
        }
      }
    }

    Timer {
      id: failureTimer
      interval: 2000
      running: row.isFailed && row.isPasswordOpen
      onTriggered: {
        root.failureSsid = ""
        root.failureReason = ""
        root.failureIface = ""
        if (passwordPanelLoader.item) passwordPanelLoader.item.focusPassphrase()
      }
    }

    // Inline passphrase prompt — shown when we hit a protected network we
    // don't have saved credentials for, or when a connect fails because the
    // saved passphrase is wrong. Submitting (Enter or the check button) fires
    // connect; Esc cancels back to the row.
    Loader {
      id: passwordPanelLoader
      active: row.isPasswordOpen
      visible: active
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: rowMouse.bottom
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      anchors.topMargin: Style.space(4)
      height: item ? item.implicitHeight : 0
      sourceComponent: Component {
        Item {
          id: passwordPanel
          function focusPassphrase() { pwField.forceActiveFocus() }
          width: passwordPanelLoader.width
          implicitHeight: (idField.visible ? idField.implicitHeight + Style.space(4) : 0)
            + (enterpriseBox.visible ? enterpriseBox.implicitHeight + Style.space(4) : 0)
            + pwField.implicitHeight + Style.spacing.rowGap
          height: implicitHeight

      TextField {
        id: idField
        visible: row.isEnterprise && !row.isBusy && !row.isFailed
        anchors.left: parent.left
        anchors.right: connectPwBtn.left
        anchors.top: parent.top
        anchors.rightMargin: Style.space(6)
        placeholderText: "Identity (user@domain)"
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        foreground: root.bar.foreground
        horizontalPadding: Style.spacing.controlGap
        verticalPadding: Style.spacing.controlPaddingY
        enabled: !row.isBusy
        text: row.isPasswordOpen ? root.identityText : ""

        onAccepted: domainField.forceActiveFocus()
        onTextChanged: if (row.isPasswordOpen && text !== root.identityText) root.identityText = text
        Keys.onEscapePressed: root.cancelPasswordPrompt()

        onVisibleChanged: if (visible) Qt.callLater(forceActiveFocus)
        Component.onCompleted: if (visible) Qt.callLater(forceActiveFocus)
      }

      // 802.1X server verification. Without a trusted CA or a pinned server
      // domain a rogue AP can impersonate the authentication server and
      // capture the MSCHAPv2 exchange, so "system" is the default and "none"
      // is labelled insecure.
      Column {
        id: enterpriseBox
        visible: row.isEnterprise && !row.isBusy && !row.isFailed
        anchors.left: parent.left
        anchors.right: connectPwBtn.left
        anchors.top: idField.bottom
        anchors.topMargin: Style.space(4)
        anchors.rightMargin: Style.space(6)
        spacing: Style.space(4)

        ButtonGroup {
          width: parent.width
          options: [
            { value: "system", label: "System CAs", tooltip: "Verify the server against the system CA store — requires the server domain" },
            { value: "file", label: "CA file…", tooltip: "Verify with a specific CA certificate file" },
            { value: "none", label: "None (insecure)", tooltip: "No server verification — a rogue AP could steal these credentials" }
          ]
          value: root.caMode
          foreground: root.bar.foreground
          fontFamily: root.bar.fontFamily
          fontSize: Style.font.bodySmall
          focusable: false
          onChanged: function(v) { root.caMode = v }
        }

        Row {
          visible: root.caMode === "file"
          width: parent.width
          spacing: Style.space(6)

          PanelActionButton {
            id: caPickButton
            iconText: "󰝰"
            tooltipText: "Select CA certificate…"
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
            onClicked: root.openCaFilePicker()
          }

          Text {
            width: parent.width - caPickButton.width - parent.spacing
            anchors.verticalCenter: parent.verticalCenter
            text: root.caFilePath !== "" ? root.caFilePath : "No CA certificate selected"
            textFormat: Text.PlainText
            color: root.bar.foreground
            opacity: root.caFilePath !== "" ? 1 : 0.6
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideMiddle
          }
        }

        TextField {
          id: domainField
          width: parent.width
          placeholderText: root.caMode === "system" ? "Server domain (required)" : "Server domain (optional)"
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          foreground: root.bar.foreground
          horizontalPadding: Style.spacing.controlGap
          verticalPadding: Style.spacing.controlPaddingY
          enabled: !row.isBusy
          text: row.isPasswordOpen ? root.domainText : ""

          onAccepted: pwField.forceActiveFocus()
          onTextChanged: if (row.isPasswordOpen && text !== root.domainText) root.domainText = text
          Keys.onEscapePressed: root.cancelPasswordPrompt()
        }
      }

      TextField {
        id: pwField
        visible: !row.isBusy && !row.isFailed
        anchors.left: parent.left
        anchors.right: connectPwBtn.left
        anchors.bottom: parent.bottom
        anchors.bottomMargin: Style.spacing.rowGap / 2
        anchors.rightMargin: Style.space(6)
        password: true
        placeholderText: "Passphrase"
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        foreground: root.bar.foreground
        horizontalPadding: Style.spacing.controlGap
        verticalPadding: Style.spacing.controlPaddingY
        enabled: !row.isBusy
        text: row.isPasswordOpen ? root.passwordText : ""

        onAccepted: row.submitCredentials()
        onTextChanged: if (row.isPasswordOpen && text !== root.passwordText) root.passwordText = text
        Keys.onEscapePressed: root.cancelPasswordPrompt()

        onVisibleChanged: if (visible && !row.isEnterprise) Qt.callLater(forceActiveFocus)
        Component.onCompleted: if (visible && !row.isEnterprise) Qt.callLater(forceActiveFocus)
      }

      BorderSurface {
        id: statusMsgWrapper
        visible: row.isBusy || row.isFailed
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        height: Style.spacing.controlHeight
        color: Style.normalFillFor(root.bar.foreground)
        borderSpec: Border.controlSpec("normal", root.bar.foreground, Commons.Color.accent)
        radius: Style.cornerRadius

        Text {
          textFormat: Text.PlainText
          anchors.fill: parent
          horizontalAlignment: Text.AlignHCenter
          verticalAlignment: Text.AlignVCenter
          text: row.isFailed ? "Wrong password" : "Connecting..."
          color: row.isFailed ? root.bar.urgent : root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
        }
      }

      // 22×22 right-anchored to line up with lockIndicator above. Esc closes
      // the prompt (handled by pwField.Keys.onEscapePressed)
      // so there's no separate cancel button.
      PanelActionButton {
        id: connectPwBtn
        visible: !row.isBusy && !row.isFailed
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        enabled: row.net && pwField.text.length > 0
          && (!row.isEnterprise || (idField.text.length > 0
            && (root.caMode !== "file" || root.caFilePath !== "")
            && (root.caMode !== "system" || root.domainText.trim() !== "")))
        iconText: "󰄬"
        tooltipText: "Connect"
        foreground: root.bar.foreground
        fontFamily: root.bar.fontFamily
        onClicked: row.submitCredentials()
      }
        }
      }
    }
  }


  component DetailValue: InfoValue {
    property bool copyable: false
    property string tooltipText: "Copy to clipboard"

    Layout.fillWidth: true
    horizontalAlignment: Text.AlignRight

    MouseArea {
      id: valueMouse
      anchors.fill: parent
      enabled: copyable && parent.text !== ""
      hoverEnabled: enabled
      cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.copyToClipboard(parent.text)
    }

    PanelToolTip {
      visible: valueMouse.enabled && valueMouse.containsMouse
      text: tooltipText
      fontFamily: root.bar.fontFamily
    }
  }

  component InfoLabel: Text {
    textFormat: Text.PlainText
    color: root.bar.foreground
    opacity: 0.6
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.bodySmall
  }

  component InfoValue: Text {
    textFormat: Text.PlainText
    color: root.bar.foreground
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.bodySmall
  }
}
