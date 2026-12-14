import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// omarchy-proton bar widget: the external IP of regular traffic and of the
// torrent tunnel, plus a panel to switch the desktop VPN, import configs from
// the drop folder and run the leak check.
//
// This file holds no VPN logic. State comes from `vpn-status --json`, and every
// action is one of the vpnkit commands in /usr/local/bin, so what the panel
// shows is what the command line shows.
Panel {
  id: vpn
  moduleName: "io.github.ralphk-86.omarchy-proton"

  // Must match VERSION and manifest.json (tests/check.sh verifies it).
  readonly property string kitVersion: "0.5.3"

  readonly property string statusCmd: "/usr/local/bin/vpn-status"
  readonly property string toggleCmd: "/usr/local/bin/vpn-toggle"
  readonly property string syncCmd: "/usr/local/bin/vpnkit-sync"

  // Every command the panel waits for has a hard deadline (seconds). The
  // command runs under timeout(1), which puts it in a process group of its
  // own and, when time is up, signals that whole group (TERM, then KILL two
  // seconds later), so whatever it started ends with it; sudo hands the TERM
  // on to the root helper it runs. A Deadline timer on each Process is the
  // backstop: it stops the process a few seconds after its deadline.
  // Neither can promise that a root helper has ended: that is root's part
  // (one at a time under its own deadline, vpnkit_serialize in common.sh),
  // and `rootBusy` is what it reports. The panel starts nothing new until a
  // status read has confirmed that nothing is running (waitingForRoot).
  readonly property int statusSecs: 60
  readonly property int switchSecs: 120
  readonly property int syncSecs: 120
  readonly property int directSecs: 60
  readonly property int pickSecs: 900
  readonly property int verifySecs: 300
  function bounded(seconds, argv) { return ["timeout", "--kill-after=2", String(seconds)].concat(argv) }
  readonly property string verifyCmd: "/usr/local/bin/vpn-verify"
  // Runs vpn-verify and saves the report in the user's reports folder.
  readonly property string checkCmd: "/usr/local/bin/vpn-check"
  readonly property string qbtCmd: "/usr/local/bin/qbittorrent"
  readonly property string pickCmd: "/usr/local/bin/vpnkit-pick"
  readonly property string importCmd: "/usr/local/bin/vpn-import"
  // Chrome direct on/off (it also points Chrome's launcher entry at the wrapper).
  readonly property string directCmd: "/usr/local/bin/vpn-direct"
  // The torrent tunnel's interface; it exists only inside the namespace.
  property string torrentIf: "pqbt0"
  property string torrentNs: "qbtvpn"
  // The Firefox tunnel's interface and namespace (opt-in).
  property string firefoxIf: "pff0"
  property string firefoxNs: "ffvpn"
  property string regularIf: ""
  // Where vpn-check saves the leak-check reports, and the newest one.
  property string reportDir: ""
  property string lastReport: ""
  readonly property string diagnoseCmd: "/usr/local/bin/vpn-diagnose"
  // The last leak check's output, for vpn-diagnose to hand to the AI agent.
  readonly property string reportFile: (Quickshell.env("XDG_RUNTIME_DIR") || (Quickshell.env("HOME") + "/.cache")) + "/vpnkit-last-check.txt"
  // Screenshot mode: with "demoStatusFile" set on this widget's shell.json
  // entry, the widget shows that file instead of the real status and ignores
  // clicks. Used to make preview images without anyone's real servers or IPs
  // (see CONTRIBUTING.md). Unset it with an empty string.
  readonly property string demoFile: String(setting("demoStatusFile", ""))
  readonly property bool demo: demoFile !== ""
  readonly property string pluginDir: Qt.resolvedUrl(".").toString().replace(/^file:\/\//, "").replace(/\/$/, "")

  // Nerd Font glyphs, by codepoint so the file stays plain ASCII.
  readonly property string gVpn: String.fromCodePoint(0xF0582)
  readonly property string gDirect: String.fromCodePoint(0xF059F)
  readonly property string gTorrent: String.fromCodePoint(0xF01DA)
  readonly property string gCheck: String.fromCodePoint(0xF012C)
  readonly property string gCopy: String.fromCodePoint(0xF018F)
  readonly property string gAlert: String.fromCodePoint(0xF0026)
  readonly property string gBusy: String.fromCodePoint(0xF0450)
  readonly property string gMagnet: String.fromCodePoint(0xF0347)
  readonly property string gFolder: String.fromCodePoint(0xF024B)
  readonly property string gTrash: String.fromCodePoint(0xF01B4)
  readonly property string gShield: String.fromCodePoint(0xF0565)
  readonly property string gWrench: String.fromCodePoint(0xF05B7)
  readonly property string gFilePlus: String.fromCodePoint(0xF0752)
  readonly property string gRobot: String.fromCodePoint(0xF06A9)
  readonly property string gLan: String.fromCodePoint(0xF0317)
  readonly property string gLock: String.fromCodePoint(0xF033E)
  readonly property string gUnlock: String.fromCodePoint(0xF033F)
  readonly property string gEye: String.fromCodePoint(0xF0208)
  readonly property string gEyeOff: String.fromCodePoint(0xF0209)
  readonly property string gFirefox: String.fromCodePoint(0xF0239)

  // --- state from vpn-status -------------------------------------------------
  property bool loaded: false
  property bool installed: true
  property string version: ""
  property string folder: ""
  property string prefix: ""
  property int inbox: 0
  property bool desktopVpn: false
  property string conn: ""
  property string externalIp: ""
  // Kill switch: armed when a server is picked, removed only by "Normal
  // connection". `blocked` = a VPN is wanted but no tunnel is up, so regular
  // traffic is being rejected instead of leaving from the home IP.
  property bool killswitch: false
  property string wanted: ""
  property bool blocked: false
  // A root operation has not finished, whoever started it (also a panel that
  // has since been unloaded), or nobody has confirmed yet that it has. Only a
  // status read that started after the last change ended and says so in so
  // many words clears it; a failed, timed-out or unreadable read sets it.
  // Starts set: a panel just loaded knows nothing yet.
  property bool rootBusy: true
  // The last status read could be read and asked root (else the message says
  // so instead of "still running").
  property bool rootKnown: false
  // Moves on each time a change ends; a status read records it when it starts.
  property int rootEpoch: 0
  property int statusEpoch: -1
  property bool qbtKnown: false
  property bool qbtConfigured: true
  property bool qbtNs: false
  property bool qbtTunnel: false
  property string qbtIp: ""
  property string qbtServer: ""
  property string qbtConn: ""
  property string pendingTorrent: ""
  property string pendingDirect: ""
  property string pendingSsh: ""
  // Which traffic the server list is choosing for: "regular" or "torrents".
  property string tab: "regular"
  property bool qbtRunning: false
  property bool qbtProtected: false
  property bool qbtUnprotected: false
  // The Firefox tunnel (opt-in): vpn-status's ff_* fields, shown as they are.
  property bool ffKnown: false
  property bool ffConfigured: false
  property bool ffNs: false
  property bool ffTunnel: false
  property string ffIp: ""
  property string ffServer: ""
  property string ffConn: ""
  property bool ffRunning: false
  property bool ffProtected: false
  property bool ffUnprotected: false
  property var ffPids: []
  // Other torrent apps running outside the tunnel (only qBittorrent is routed in).
  property var otherApps: []
  readonly property string otherAppsText: otherApps.join(", ")
  property var profiles: []
  // Chrome direct (opt-in): Chrome keeps the normal connection while a server
  // is selected. The checks are vpn-status's; null there means unknown.
  property bool directAvailable: false
  property bool directEnabled: false
  property bool directKnown: false
  property string directDns: ""
  property bool directWorking: true
  property bool directDnsOk: true
  property bool directOverrideOk: true
  property bool directOutside: false
  property var directHelpers: []
  // Programs in Chrome direct's slice that are not Chrome, once two polls in
  // a row have seen them (directOthersSeen holds the last poll's).
  property var directOthers: []
  property var directOthersSeen: []
  // SSH direct (opt-in): new connections to the SSH ports keep the normal
  // connection while a server is selected. vpn-status's ssh_direct_* fields.
  property bool sshEnabled: false
  property bool sshKnown: false
  property bool sshPortsOk: true
  property bool sshWorking: true
  property var sshPorts: []

  property string pendingTarget: ""
  property string armedRemove: ""
  property string message: ""
  property string lastError: ""
  // Omarchy's default AI agent (`omarchy default agent`); empty when none.
  property string aiAgent: ""
  property string verifySummary: ""
  property var verifyFailures: []
  property bool blinkOn: true

  // --- derived ---------------------------------------------------------------
  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property color hoverFill: Style.hoverFillFor(foreground, Color.accent)
  readonly property color selectedFill: Style.selectedFillFor(foreground, Color.accent)
  readonly property bool vertical: bar ? bar.vertical : false

  readonly property bool busy: actionProcess.running
  // A change the panel started is still running (each goes through root).
  readonly property bool changing: actionProcess.running || syncProcess.running || pickProcess.running
    || torrentProcess.running || directProcess.running || sshProcess.running || removeProcess.running
  readonly property bool syncing: syncProcess.running || pickProcess.running
  readonly property bool switchingTorrent: torrentProcess.running
  readonly property bool verifying: verifyProcess.running
  readonly property bool switchingDirect: directProcess.running
  readonly property bool switchingSsh: sshProcess.running
  // Setup runs in a visible Omarchy terminal (sudo asks there), the same way
  // Omarchy's own installers do. The panel only knows it was started; it is
  // done when the installed version matches this widget's.
  property bool settingUp: false
  readonly property bool needsUpdate: installed && loaded && version !== kitVersion
  readonly property bool needsSetup: !installed || needsUpdate

  // The one signal that must never be missed: qBittorrent outside the tunnel.
  readonly property bool danger: qbtUnprotected || otherApps.length > 0
  readonly property bool torrentDown: loaded && qbtKnown && qbtConfigured && !qbtTunnel
  // Firefox outside its tunnel is as loud as qBittorrent outside its own.
  readonly property bool ffDanger: ffUnprotected
  readonly property bool ffDown: loaded && ffKnown && ffConfigured && !ffTunnel
  // A VPN that is up without its kill switch was started before the hook ran.
  readonly property bool unguarded: desktopVpn && !killswitch
  // Chrome direct is on but something is wrong with it, or something that is
  // not Chrome uses the home IP through it.
  readonly property bool directProblem: directEnabled
    && (!directKnown || !directWorking || !directDnsOk || !directOverrideOk || directOthers.length > 0)
  // SSH direct is on but its ports are not valid or its rules are missing.
  readonly property bool sshProblem: sshEnabled && (!sshKnown || !sshPortsOk || !sshWorking)
  readonly property bool alert: danger || ffDanger || torrentDown || ffDown || blocked || unguarded || directProblem || sshProblem

  // Two of those states come and go on their own while a command runs, so they
  // are not alarms until they have held still. Picking a server arms the kill
  // switch before the profile connects, and "Normal connection" removes it only
  // after the profile is down, so both paths pass through "a server is wanted
  // but no tunnel is up" (`blocked`) for a moment; switching the torrent server
  // takes its tunnel down and back up the same way. The bar and the panel show
  // the live state, as they should, but a toast - which survives Do Not Disturb
  // and can hand the problem to an AI agent - waits for the state to settle.
  // `danger` is never debounced: qBittorrent outside its tunnel is reported the
  // moment it is seen.
  readonly property bool settling: busy || syncing || switchingTorrent || settingUp
  // Two polls plus a margin: long enough to cover switching a server, short
  // enough that a real drop is still reported while it matters.
  readonly property int settleMs: Math.max(8000, refreshIntervalSec * 2000 + 3000)
  property bool blockedSteady: false
  property bool torrentDownSteady: false
  readonly property bool showIps: setting("showIps", true) !== false
  readonly property int refreshIntervalSec: {
    var n = parseInt(String(setting("refreshIntervalSec", 5)), 10)
    return isFinite(n) ? Math.max(2, Math.min(300, n)) : 5
  }

  // The state of regular traffic as one glyph, in the bar and the panel header:
  // a closed lock = through a server with the kill switch armed; an open lock =
  // a VPN is up without its kill switch (shown urgent); the globe = your own
  // connection, no VPN; the alert = blocked by the kill switch. The globe is
  // never left out, so with the IPs hidden the widget stays a visible target.
  readonly property string regularGlyph: !installed ? gWrench
    : (blocked ? gAlert : (desktopVpn ? (killswitch ? gLock : gUnlock) : gDirect))

  readonly property string regularText: blocked ? "blocked" : (externalIp !== "" ? externalIp : "...")
  readonly property string torrentText: qbtTunnel ? (qbtIp !== "" ? qbtIp : "...") : (qbtKnown ? "down" : "?")
  readonly property string ffText: ffTunnel ? (ffIp !== "" ? ffIp : "...") : (ffKnown ? "down" : "?")
  readonly property string barText: {
    if (!installed) return gWrench
    if (danger) return gAlert + " TORRENT LEAK"
    if (ffDanger) return gAlert + " FIREFOX LEAK"
    var regular = regularGlyph
    var showTorrent = qbtConfigured || qbtRunning
    if (vertical || !showIps)
      return regular + (showTorrent ? " " + gTorrent : "") + (ffConfigured ? " " + gFirefox : "")
    return regular + " " + regularText + (showTorrent ? "  " + gTorrent + " " + torrentText : "")
      + (ffConfigured ? "  " + gFirefox + " " + ffText : "")
  }

  readonly property string heroTitle: !installed ? "Setup needed"
    : (blocked && !settling ? "Traffic blocked" : (desktopVpn ? prettyName(conn) : "Normal connection"))
  readonly property string heroMeta: !installed ? "One step left before the VPN works"
    : (busy ? "Switching"
      : (blocked ? (wanted !== "" ? prettyName(wanted) : "The VPN") + " is down, kill switch is holding"
        : (unguarded ? "VPN is on WITHOUT the kill switch, pick it again"
          : (desktopVpn ? "Through the VPN, kill switch on" : "Regular traffic uses your own IP"))))

  readonly property string torrentTitle: {
    if (!qbtKnown) return "Status unavailable"
    if (!qbtConfigured) return "No torrent tunnel yet"
    if (qbtTunnel) return (qbtServer !== "" ? prettyName(qbtServer) : "Tunnel up") + (qbtIp !== "" ? " · " + qbtIp : "")
    return qbtNs ? "Tunnel down, torrents blocked" : "Tunnel not started, torrents blocked"
  }
  readonly property string torrentDetail: {
    if (qbtUnprotected) return "qBittorrent is running OUTSIDE the tunnel. Close it now."
    if (otherApps.length > 0) return otherAppsText + " is not in the torrent tunnel: it uses your regular connection. Close it and use qBittorrent."
    if (!qbtConfigured) return "Put one config in the torrent subfolder, then refresh. Until then qBittorrent will not start."
    if (qbtProtected) return "qBittorrent is running inside the tunnel"
    if (qbtRunning) return "qBittorrent is running, location unknown"
    return "qBittorrent is not running"
  }
  readonly property string ffTitle: {
    if (!ffKnown) return "Status unavailable"
    if (ffTunnel) return ffConn !== "" ? prettyName(ffConn) : (ffServer !== "" ? prettyName(ffServer) : "tunnel up")
    return ffNs ? "Tunnel down, Firefox blocked" : "Tunnel not started, Firefox blocked"
  }
  readonly property string ffDetail: {
    if (ffUnprotected) return "Firefox is running OUTSIDE its tunnel" + (ffPids.length > 0 ? " (pid " + ffPids.join(", ") + ")" : "") + ". Close it, then start it again."
    if (!ffKnown) return "State unknown: it could not be checked"
    if (ffProtected) return "Firefox is running inside its tunnel"
    if (ffRunning) return "Firefox is running, location unknown"
    return "Firefox is not running. It always starts inside its tunnel"
  }
  readonly property string directDetail: {
    if (!directKnown) return "State unknown: it could not be checked"
    if (!directWorking) return "Not working: its service or rules are missing. Turn it off and on again"
    if (directOthers.length > 0) return directOthers.join(", ") + " is not Chrome but uses your own IP too. Close it"
    if (!directDnsOk) return "DIRECT_DNS (" + directDns + ") does not answer: Chrome cannot look up names"
    if (!directOverrideOk) return "Chrome no longer uses DIRECT_DNS only. Restart Chrome"
    var parts = ["Your own IP", directDns !== "" ? "DNS " + directDns : "system DNS"]
    if (directHelpers.length > 0) parts.push("also " + directHelpers.join(", "))
    if (directOutside) parts.push("restart Chrome: it still uses the VPN")
    return parts.join(" \u00b7 ")
  }
  // "port 22", "ports 22, 2222"
  readonly property string sshPortsText: (sshPorts.length === 1 ? "port " : "ports ") + (sshPorts.length > 0 ? sshPorts.join(", ") : "?")
  readonly property string sshDetail: {
    if (!sshPortsOk) return "Not working: DIRECT_SSH_PORTS in /etc/vpnkit/vpnkit.conf is not valid"
    if (!sshKnown) return "State unknown: it could not be checked"
    if (!sshWorking) return "Not working: its rules, or the kill switch's line for them, are missing. Turn it off and on again"
    return "Your own IP for new SSH connections \u00b7 everything else follows the bar"
  }
  readonly property string folderShort: homeShort(folder)
  function homeShort(path) { return String(path || "").replace(/^\/home\/[^\/]+/, "~") }

  // Cursor rows, top to bottom.
  property bool cursorActive: false
  property int cursorIndex: 0
  readonly property int setupIndex: needsSetup ? 0 : -1
  readonly property int baseIndex: needsSetup ? 1 : 0
  // "Normal connection" exists for regular traffic only: torrents never
  // leave without a tunnel.
  readonly property int offIndex: tab === "regular" ? baseIndex : -1
  readonly property int firstServerIndex: tab === "regular" ? baseIndex + 1 : baseIndex
  readonly property int refreshIndex: firstServerIndex + profiles.length
  readonly property int pickIndex: refreshIndex + 1
  readonly property int launchIndex: pickIndex + 1
  readonly property int verifyIndex: launchIndex + 1
  // "Troubleshoot with AI" appears only when something is wrong.
  readonly property bool showAi: installed && (verifyFailures.length > 0 || blockedSteady || torrentDownSteady || danger || ffDanger)
  readonly property int aiIndex: showAi ? verifyIndex + 1 : -1
  // The Chrome direct switch, when Chrome is installed (or it is on).
  readonly property bool showDirect: installed && (directAvailable || directEnabled)
  readonly property int directIndex: showDirect ? (showAi ? aiIndex : verifyIndex) + 1 : -1
  // The SSH direct switch, always (once installed).
  readonly property int sshIndex: installed ? (showDirect ? directIndex : (showAi ? aiIndex : verifyIndex)) + 1 : -1
  // The bar display setting is the last row.
  readonly property int ipsIndex: installed ? sshIndex + 1 : -1
  readonly property int rowCount: installed ? ipsIndex + 1 : 1

  // "proton-se-21" -> "Sweden 21", "vpn-us-ny-45" -> "USA NY 45"
  function prettyName(name) {
    var s = String(name || "")
    if (prefix !== "" && s.indexOf(prefix + "-") === 0) s = s.slice(prefix.length + 1)
    var parts = s.split("-")
    if (!/^[a-z]{2}$/i.test(parts[0])) return s
    var country = {
      ca: "Canada", se: "Sweden", us: "USA", uk: "UK", gb: "UK",
      nl: "Netherlands", ch: "Switzerland", de: "Germany", fr: "France",
      jp: "Japan", au: "Australia", is: "Iceland", es: "Spain", it: "Italy",
      no: "Norway", pl: "Poland", fi: "Finland", dk: "Denmark", ie: "Ireland",
      ro: "Romania", at: "Austria", be: "Belgium", sg: "Singapore", mx: "Mexico",
      br: "Brazil", cz: "Czechia", pt: "Portugal", hk: "Hong Kong", in: "India"
    }[parts[0].toLowerCase()] || parts[0].toUpperCase()
    var rest = []
    for (var i = 1; i < parts.length; i++) rest.push(/^\d+$/.test(parts[i]) ? parts[i] : parts[i].toUpperCase())
    return rest.length > 0 ? country + " " + rest.join(" ") : country
  }

  function refresh(force) {
    if (statusProcess.running) return
    var args = force ? "--refresh --json" : "--json"
    statusProcess.command = bounded(statusSecs, demo
      ? ["cat", demoFile]
      : ["bash", "-c", "[ -x " + statusCmd + " ] || exit 127; exec " + statusCmd + " " + args])
    statusEpoch = rootEpoch
    statusProcess.running = true
  }

  function applyStatus(exitCode, output) {
    // Whatever goes wrong below, nothing has been confirmed.
    rootBusy = true
    rootKnown = false
    if (exitCode === 127) { installed = false; loaded = true; return }
    installed = true
    var j = null
    try { j = JSON.parse(String(output || "").trim()) } catch (e) { return }
    if (!j) return
    version = String(j.version || "")
    folder = String(j.folder || "")
    prefix = String(j.prefix || "")
    inbox = parseInt(j.inbox, 10) || 0
    desktopVpn = j.desktop_vpn === true
    conn = String(j.conn || "")
    externalIp = j.external_ip && j.external_ip !== "unknown" && j.external_ip !== "blocked" ? String(j.external_ip) : ""
    killswitch = j.killswitch === true
    wanted = String(j.wanted || "")
    blocked = j.blocked === true
    qbtKnown = j.qbt_known === true
    // Idle only when the read ended well, root was asked, and it said false.
    rootKnown = exitCode === 0 && qbtKnown
    if (rootKnown && j.root_busy === false) {
      // A read that began before the last change ended may describe the
      // moment before it: ask again rather than trust it.
      if (statusEpoch === rootEpoch) rootBusy = false
      else Qt.callLater(function() { vpn.refresh(false) })
    }
    qbtConfigured = j.qbt_configured !== false
    qbtNs = j.qbt_ns === true
    qbtTunnel = j.qbt_tunnel === true
    qbtIp = String(j.qbt_ip || "")
    qbtServer = String(j.qbt_server || "")
    qbtConn = String(j.qbt_conn || "")
    qbtRunning = j.qbt_running === true
    qbtProtected = j.qbt_protected === true
    qbtUnprotected = j.qbt_unprotected === true
    ffKnown = j.ff_known === true
    ffConfigured = j.ff_configured === true
    ffNs = j.ff_ns === true
    ffTunnel = j.ff_tunnel === true
    ffIp = String(j.ff_ip || "")
    ffServer = String(j.ff_server || "")
    ffConn = String(j.ff_conn || "")
    ffRunning = j.ff_running === true
    ffProtected = j.ff_protected === true
    ffUnprotected = j.ff_unprotected === true
    var ffp = j.ff_pids instanceof Array ? j.ff_pids : []
    if (JSON.stringify(ffp) !== JSON.stringify(ffPids)) ffPids = ffp
    var apps = j.other_torrent_apps instanceof Array ? j.other_torrent_apps : []
    if (JSON.stringify(apps) !== JSON.stringify(otherApps)) otherApps = apps
    directAvailable = j.direct_available === true
    directEnabled = j.direct_enabled === true
    directKnown = j.direct_known === true
    directDns = String(j.direct_dns || "")
    // Only a plain true counts as fine; null (unknown) does not.
    directWorking = j.direct_unit === true && j.direct_rules === true
    directDnsOk = j.direct_dns_ok === true
    directOverrideOk = j.direct_override_ok !== false
    directOutside = j.direct_chrome_outside === true
    var helpers = j.direct_helpers instanceof Array ? j.direct_helpers : []
    if (JSON.stringify(helpers) !== JSON.stringify(directHelpers)) directHelpers = helpers
    // Like a drop, something that is not Chrome is an alarm only once it holds
    // still: two polls in a row. Short-lived steps (Chrome's start-up, an app
    // it hands to xdg-open on its way out of the slice) are not. The leak
    // check (vpn-verify) still names them at once.
    var others = j.direct_others instanceof Array ? j.direct_others : []
    var seen = directOthersSeen
    var steady = others.filter(function (n) { return seen.indexOf(n) >= 0 })
    if (JSON.stringify(others) !== JSON.stringify(directOthersSeen)) directOthersSeen = others
    if (JSON.stringify(steady) !== JSON.stringify(directOthers)) directOthers = steady
    sshEnabled = j.ssh_direct_enabled === true
    sshKnown = j.ssh_direct_known === true
    sshPortsOk = j.ssh_direct_ports_ok !== false
    // Only a plain true counts as fine; null (unknown) does not.
    sshWorking = j.ssh_direct_rules === true
    var sp = j.ssh_direct_ports instanceof Array ? j.ssh_direct_ports : []
    if (JSON.stringify(sp) !== JSON.stringify(sshPorts)) sshPorts = sp
    aiAgent = String(j.ai_agent || "")
    torrentIf = String(j.torrent_if || "pqbt0")
    torrentNs = String(j.torrent_ns || "qbtvpn")
    firefoxIf = String(j.firefox_if || "pff0")
    firefoxNs = String(j.firefox_ns || "ffvpn")
    regularIf = String(j.regular_if || "")
    reportDir = String(j.report_dir || "")
    if (demo) {
      message = ""; lastError = ""
      if (j.demo_verify) verifySummary = String(j.demo_verify)
      if (j.demo_report) lastReport = String(j.demo_report)
      if (j.demo_tab === "regular" || j.demo_tab === "torrents") tab = j.demo_tab
    }
    var next = j.profiles instanceof Array ? j.profiles : []
    if (JSON.stringify(next) !== JSON.stringify(profiles)) profiles = next
    // Whatever is already wrong when the panel starts is shown, not announced:
    // the settled states are seeded here, while `loaded` is still false, so the
    // handlers they trigger send nothing.
    if (!loaded) {
      blockedSteady = blocked
      torrentDownSteady = torrentDown
    }
    loaded = true
    if (cursorIndex >= rowCount) cursorIndex = rowCount - 1
  }

  // Asked by every action that changes something; says why nothing happens.
  function waitingForRoot() {
    if (!changing && !rootBusy) return false
    message = ""
    lastError = !loaded ? "Still reading the status. Try again in a moment."
      : changing ? "The previous operation is still running. Try again in a moment."
      // Helpers older than 0.5.2 do not report whether an operation is running.
      : needsUpdate ? "Update the system part first (top of this panel). Until the helpers match the widget, it cannot confirm that no other operation is running."
      : rootKnown ? "The previous operation is still running. Try again in a moment."
      : "Could not confirm that the previous operation has finished. Wait a moment and try again; if this stays, run vpn-status in a terminal."
    refresh(false)
    return true
  }

  // Called when a change ends: until a status read started after this says
  // otherwise, its root part may still be running.
  function changeEnded() {
    rootEpoch += 1
    rootBusy = true
  }

  function switchTo(name) {
    if (busy || !installed) return
    if (demo) return
    if (waitingForRoot()) return
    // Nothing to do only when the requested state is fully in place already.
    if (name === "off" ? (!desktopVpn && !killswitch) : (desktopVpn && conn === name && killswitch)) return
    if (name !== "off" && name === qbtConn) {
      lastError = prettyName(name) + " carries the torrent tunnel. Pick another server, or choose a different torrent server first."
      return
    }
    if (name !== "off" && name === ffConn) {
      lastError = prettyName(name) + " carries the Firefox tunnel. Pick another server."
      return
    }
    pendingTarget = name
    lastError = ""
    message = ""
    actionProcess.command = bounded(switchSecs, [toggleCmd, name])
    actionProcess.running = true
  }

  // Right click: off, or the first server that no tunnel uses.
  function quickToggle() {
    if (desktopVpn || killswitch) { switchTo("off"); return }
    var free = profiles.filter(function (p) { return p !== qbtConn && p !== ffConn })
    if (free.length > 0) switchTo(free[0])
  }

  // Refresh: import whatever is waiting in the drop folder, then re-read status.
  function sync() {
    if (syncing || !installed) return
    if (demo) return
    if (waitingForRoot()) return
    lastError = ""
    message = ""
    syncProcess.command = bounded(syncSecs, ["sudo", "-n", syncCmd, "sync"])
    syncProcess.running = true
  }

  function applySync(exitCode, output) {
    var j = null
    try { j = JSON.parse(String(output || "").trim()) } catch (e) {}
    if (exitCode === 75) {
      lastError = "The previous operation is still running. Try again in a moment."
      refresh(true)
      return
    }
    if (exitCode !== 0 || !j) {
      lastError = "Could not read the folder. Run setup again from this panel."
      refresh(true)
      return
    }
    var parts = []
    var imported = j.imported instanceof Array ? j.imported : []
    if (imported.length > 0) {
      var names = []
      for (var i = 0; i < imported.length; i++) names.push(prettyName(imported[i]))
      parts.push("Imported " + names.join(", ") + ".")
    }
    if (j.torrent) parts.push("Torrent tunnel: " + prettyName(j.torrent) + ".")
    if (j.firefox) parts.push("Firefox tunnel: " + prettyName(j.firefox) + ".")
    if (j.note) parts.push(String(j.note))
    var skipped = j.skipped instanceof Array ? j.skipped : []
    var errors = []
    for (var k = 0; k < skipped.length; k++) errors.push(skipped[k].file + ": " + skipped[k].reason)
    if (parts.length === 0 && errors.length === 0) parts.push("Nothing new in " + folderShort + ".")
    message = parts.join(" ")
    lastError = errors.join("\n")
    refresh(true)
  }

  function inRegularUse(name) { return (desktopVpn && conn === name) || wanted === name }

  // Choose which server carries the torrent tunnel.
  function chooseTorrent(name) {
    if (demo || switchingTorrent || !installed || name === qbtConn) return
    if (waitingForRoot()) return
    if (inRegularUse(name)) {
      lastError = prettyName(name) + " carries your regular traffic. One config cannot be used twice at the same time."
      return
    }
    if (name === ffConn) {
      lastError = prettyName(name) + " carries the Firefox tunnel. Pick another server for torrents."
      return
    }
    if (qbtRunning) {
      lastError = "Close qBittorrent first, then choose its server."
      return
    }
    lastError = ""
    message = ""
    pendingTorrent = name
    torrentProcess.command = bounded(switchSecs, ["sudo", "-n", syncCmd, "torrent", name])
    torrentProcess.running = true
  }

  // Chrome direct on or off. Turning it off is refused while Chrome runs in
  // its slice; the helper's message says so and is shown as the error.
  function setDirect(on) {
    if (demo || switchingDirect || !installed) return
    if ((on === true) === directEnabled) return
    if (waitingForRoot()) return
    lastError = ""
    message = ""
    pendingDirect = on ? "on" : "off"
    directProcess.command = bounded(directSecs, [directCmd, pendingDirect])
    directProcess.running = true
  }

  // SSH direct on or off.
  function setSsh(on) {
    if (demo || switchingSsh || !installed) return
    if ((on === true) === sshEnabled) return
    if (waitingForRoot()) return
    lastError = ""
    message = ""
    pendingSsh = on ? "on" : "off"
    sshProcess.command = bounded(directSecs, [directCmd, "ssh", pendingSsh])
    sshProcess.running = true
  }

  // First click arms, a second click within three seconds deletes.
  function requestRemove(name) {
    if (removeProcess.running) return
    if (demo) return
    if (waitingForRoot()) return
    if (armedRemove !== name) {
      armedRemove = name
      disarmTimer.restart()
      return
    }
    armedRemove = ""
    lastError = ""
    message = ""
    removeProcess.command = bounded(syncSecs, ["sudo", "-n", syncCmd, "remove", name])
    removeProcess.running = true
  }

  // Choose configs in the standard file dialog; they are moved into the drop
  // folder and imported (vpn-import), exactly like Refresh.
  function pickFiles() {
    if (demo || syncing || !installed) return
    if (waitingForRoot()) return
    lastError = ""
    message = ""
    pickProcess.command = bounded(pickSecs, ["bash", "-c", "files=$(" + pickCmd + ") || exit 3; mapfile -t f <<<\"$files\"; exec " + importCmd + " \"${f[@]}\""])
    pickProcess.running = true
    close()
  }

  // Desktop notifications for the moments that matter, only on a change of
  // state (never at startup, never in screenshot mode). Sent the way Omarchy's
  // own crash watcher does it: critical ones get through Do Not Disturb, and
  // when there is a problem and an AI agent is chosen, clicking the toast
  // starts vpn-diagnose, which hands the problem to that agent.
  function notify(urgency, title, body, problem) {
    if (demo || !loaded) return
    var argv = ["omarchy-notification-send", "--urgency", urgency,
                "--glyph", urgency === "critical" ? gAlert : gVpn]
    if (urgency !== "critical") argv.push("--app-name", "VPN")
    var ai = (problem || "") !== "" && aiAgent !== ""
    argv.push(title, ai ? body + " Click to troubleshoot with AI." : body)
    // --exec takes the rest of the line as argv; the shell never re-parses it.
    if (ai) argv.push("--exec", diagnoseCmd, problem)
    Quickshell.execDetached(argv)
  }
  // A state that is still settling is dropped, not queued: when it clears by
  // itself the timer below stops and nothing is ever sent.
  onBlockedChanged: if (!blocked) blockedSteady = false
  onTorrentDownChanged: if (!torrentDown) torrentDownSteady = false
  onBlockedSteadyChanged: if (blockedSteady) notify("critical", "VPN dropped",
    (wanted !== "" ? prettyName(wanted) : "The server") + " is not connected. The kill switch is blocking regular traffic until you pick a server or Normal connection.",
    "The VPN dropped: " + (wanted !== "" ? wanted : "the chosen server") + " is selected but not connected, so the kill switch is blocking regular traffic.")
  onTorrentDownSteadyChanged: if (torrentDownSteady) notify("normal", "Torrent tunnel down",
    "qBittorrent has no network until the tunnel is back. Nothing leaks.",
    "The torrent tunnel (namespace qbtvpn) is down, so qBittorrent has no network.")
  onQbtUnprotectedChanged: if (qbtUnprotected) notify("critical", "qBittorrent is outside the tunnel",
    "A qBittorrent process is running outside the VPN namespace. Close it now.",
    "A qBittorrent process is running outside the qbtvpn namespace, so its traffic may not go through the tunnel.")
  onFfUnprotectedChanged: if (ffUnprotected) notify("critical", "Firefox is outside its tunnel",
    "A Firefox is running outside the Firefox tunnel. Close it, then start Firefox again.",
    "A Firefox process is running outside the " + firefoxNs + " namespace, so its browsing does not go through the Firefox tunnel.")
  onOtherAppsTextChanged: if (otherAppsText !== "") notify("critical", otherAppsText + " is not in the torrent tunnel",
    "Only qBittorrent opened from this panel or its launcher uses the torrent tunnel. " + otherAppsText + " uses your regular connection. Close it and use qBittorrent.",
    "A torrent app other than qBittorrent (" + otherAppsText + ") is running outside the qbtvpn namespace, so it uses the regular connection instead of the torrent tunnel.")

  // The problem as one sentence for the agent, from what the panel knows now.
  function currentProblem() {
    if (verifyFailures.length > 0)
      return "The leak check (vpn-verify) found " + verifyFailures.length + " failing check" + (verifyFailures.length === 1 ? "" : "s") + "."
    if (qbtUnprotected) return "A qBittorrent process is running outside the qbtvpn namespace."
    if (otherApps.length > 0) return "A torrent app other than qBittorrent (" + otherAppsText + ") is running outside the qbtvpn namespace."
    if (ffUnprotected) return "A Firefox process is running outside the " + firefoxNs + " namespace, so its browsing does not go through the Firefox tunnel."
    if (blockedSteady) return "The VPN dropped: " + (wanted !== "" ? wanted : "the chosen server") + " is selected but not connected, so the kill switch is blocking regular traffic."
    if (torrentDownSteady) return "The torrent tunnel (namespace qbtvpn) is down, so qBittorrent has no network."
    return ""
  }

  function troubleshoot() {
    if (demo || !installed) return
    Quickshell.execDetached([diagnoseCmd, currentProblem()])
    close()
  }

  function verify() {
    if (verifying || !installed) return
    if (demo) return
    verifySummary = ""
    verifyFailures = []
    // vpn-check saves the report as you in the reports folder; only
    // vpn-verify runs as root. A system part from before vpn-check existed
    // gets the old way: the report kept for this session only.
    verifyProcess.command = bounded(verifySecs, ["bash", "-c",
      "if [ -x \"$1\" ]; then exec \"$1\"; fi; sudo -n \"$2\" 2>&1 | tee \"$3\"",
      "vpn-check", checkCmd, verifyCmd, reportFile])
    verifyProcess.running = true
  }

  function applyVerify(output) {
    var lines = String(output || "").split("\n")
    var fails = []
    var summary = ""
    for (var i = 0; i < lines.length; i++) {
      var f = lines[i].match(/\[FAIL\]\s*(.*)$/)
      if (f) fails.push(f[1])
      var r = lines[i].match(/Result:\s*(\d+) passed,\s*(\d+) failed/)
      var saved = lines[i].match(/^Report saved:\s*(.*)$/)
      if (saved) lastReport = saved[1]
      if (r) summary = r[2] === "0" ? r[1] + " checks passed, no leaks found" : r[2] + " of " + (parseInt(r[1], 10) + parseInt(r[2], 10)) + " checks FAILED"
    }
    verifyFailures = fails
    verifySummary = summary !== "" ? summary : "The check could not run. Run setup again from this panel."
    if (fails.length > 0)
      notify("critical", "Leak check failed",
             fails.length + (fails.length === 1 ? " check failed: " : " checks failed, first: ") + fails[0],
             currentProblem())
  }

  function runSetup() {
    if (settingUp) return
    if (demo) return
    lastError = ""
    message = "Setup is running in a terminal window. It asks for your password there."
    settingUp = true
    setupTimeout.restart()
    Quickshell.execDetached(["omarchy", "launch", "floating", "terminal", "with", "presentation",
                             Util.shellQuote(pluginDir + "/install.sh")])
    close()
  }

  function launchQbt() {
    if (!installed || qbtRunning || !qbtTunnel) return
    if (demo) return
    Quickshell.execDetached([qbtCmd])
    close()
  }

  function openReports() {
    if (reportDir === "") return
    Quickshell.execDetached(["bash", "-c", "mkdir -p " + Util.shellQuote(reportDir) + " && xdg-open " + Util.shellQuote(reportDir)])
    close()
  }

  function openFolder() {
    if (folder === "") return
    Quickshell.execDetached(["bash", "-c", "mkdir -p " + Util.shellQuote(folder + "/torrent") + " && xdg-open " + Util.shellQuote(folder)])
    close()
  }

  function copy(text) {
    if (String(text || "") === "") return
    Quickshell.execDetached(["bash", "-c", "printf %s " + Util.shellQuote(text) + " | wl-copy"])
  }

  // Show or hide the IP addresses in the bar. Written to this widget's own
  // shell.json entry through the shell's plugin API, the same way Omarchy's
  // own panels keep their settings; the CLI is the fallback.
  function setShowIps(on) {
    var entry = { id: moduleName }
    for (var key in settings) if (key !== "id") entry[key] = settings[key]
    entry.showIps = on === true
    settings = entry
    if (bar && bar.shell && typeof bar.shell.updateEntryInline === "function")
      bar.shell.updateEntryInline(moduleName, entry)
    else
      Quickshell.execDetached(["omarchy", "bar", "set", moduleName, "showIps", on ? "true" : "false", "--json"])
  }

  function setCursor(index) {
    cursorActive = true
    cursorIndex = Math.max(0, Math.min(rowCount - 1, index))
  }

  function moveCursor(dy) {
    if (!cursorActive) { cursorActive = true; return }
    setCursor(cursorIndex + dy)
  }

  function activateCursor() {
    if (!cursorActive) return
    if (cursorIndex === setupIndex) runSetup()
    else if (cursorIndex === offIndex) switchTo("off")
    else if (cursorIndex === refreshIndex) sync()
    else if (cursorIndex === pickIndex) pickFiles()
    else if (cursorIndex === launchIndex) launchQbt()
    else if (cursorIndex === verifyIndex) verify()
    else if (cursorIndex === aiIndex) troubleshoot()
    else if (cursorIndex === directIndex) setDirect(!directEnabled)
    else if (cursorIndex === sshIndex) setSsh(!sshEnabled)
    else if (cursorIndex === ipsIndex) setShowIps(!showIps)
    else if (cursorIndex >= firstServerIndex && cursorIndex < refreshIndex) pickServer(profiles[cursorIndex - firstServerIndex])
  }

  // A click on a server row: for the tab that is showing.
  function pickServer(name) {
    if (tab === "torrents") chooseTorrent(name)
    else switchTo(name)
  }

  function setTab(value) {
    if (value === tab) return
    tab = value
    lastError = ""
    if (cursorIndex >= rowCount) cursorIndex = rowCount - 1
  }

  function deleteAtCursor() {
    if (!cursorActive) return
    var i = cursorIndex - firstServerIndex
    if (i >= 0 && i < profiles.length) requestRemove(profiles[i])
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    cursorActive = false
    armedRemove = ""
    if (panelFlick) panelFlick.contentY = 0
    refresh(true)
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  Process {
    id: statusProcess
    running: false
    command: []
    stdout: StdioCollector { id: statusStdout; waitForEnd: true }
    onExited: function(exitCode) { vpn.applyStatus(exitCode, statusStdout.text) }
  }

  Process {
    id: actionProcess
    running: false
    command: []
    onExited: function(exitCode) {
      vpn.changeEnded()
      var target = vpn.pendingTarget
      vpn.pendingTarget = ""
      if (exitCode !== 0) {
        vpn.lastError = target === "off"
          ? "Could not switch to the normal connection. Run vpn-rescue in a terminal."
          : vpn.prettyName(target) + " did not answer. Traffic is blocked until you pick another server or Normal connection."
      }
      vpn.refresh(true)
    }
  }

  Process {
    id: torrentProcess
    running: false
    command: []
    stderr: StdioCollector { id: torrentStderr; waitForEnd: true }
    onExited: function(exitCode) {
      vpn.changeEnded()
      var target = vpn.pendingTorrent
      vpn.pendingTorrent = ""
      if (exitCode !== 0) vpn.lastError = String(torrentStderr.text || "").replace(/^vpnkit-sync:\s*/, "").trim() || "Could not switch the torrent server."
      else vpn.message = "Torrents now use " + vpn.prettyName(target) + "."
      vpn.refresh(true)
    }
  }

  Process {
    id: directProcess
    running: false
    command: []
    stdout: StdioCollector { id: directStdout; waitForEnd: true }
    stderr: StdioCollector { id: directStderr; waitForEnd: true }
    onExited: function(exitCode) {
      vpn.changeEnded()
      var on = vpn.pendingDirect === "on"
      vpn.pendingDirect = ""
      if (exitCode !== 0) {
        vpn.lastError = String(directStderr.text || "").split("\n").map(function(l) { return l.replace(/^(vpnkit-direct|vpn-direct|sudo):\s*/, "").trim() })
          .filter(function(l) { return l !== "" }).join("\n") || (on ? "Could not turn on Chrome direct." : "Could not turn off Chrome direct.")
      } else {
        var said = String(directStdout.text || "").split("\n").filter(function(l) { return l.trim() !== "" && !/^direct: (on|off)$/.test(l.trim()) })
        vpn.message = said.length > 0 ? said.join(" ")
          : (on ? "Chrome now uses your own IP. Start it from the launcher." : "Chrome follows the bar again.")
      }
      vpn.refresh(true)
    }
  }

  Process {
    id: sshProcess
    running: false
    command: []
    stdout: StdioCollector { id: sshStdout; waitForEnd: true }
    stderr: StdioCollector { id: sshStderr; waitForEnd: true }
    onExited: function(exitCode) {
      vpn.changeEnded()
      var on = vpn.pendingSsh === "on"
      vpn.pendingSsh = ""
      if (exitCode !== 0) {
        vpn.lastError = String(sshStderr.text || "").split("\n").map(function(l) { return l.replace(/^(vpnkit-direct|vpn-direct|sudo):\s*/, "").trim() })
          .filter(function(l) { return l !== "" }).join("\n") || (on ? "Could not turn on SSH direct." : "Could not turn off SSH direct.")
      } else {
        vpn.message = on ? "New SSH connections now use your own IP. Reconnect open ones." : "SSH follows the bar again. Reconnect open SSH connections."
      }
      vpn.refresh(true)
    }
  }

  Process {
    id: pickProcess
    running: false
    command: []
    stdout: StdioCollector { id: pickStdout; waitForEnd: true }
    onExited: function(exitCode) {
      vpn.changeEnded()
      var out = String(pickStdout.text || "").trim()
      if (exitCode === 3) return            // dialog cancelled
      if (exitCode !== 0 && out === "") vpn.notify("normal", "Import failed", "Run vpn-import in a terminal to see why.")
      else vpn.notify("normal", "Servers imported", out.split("\n").filter(function(l) { return l.indexOf("imported: ") === 0 }).map(function(l) { return vpn.prettyName(l.slice(10)) }).join(", ") || out.split("\n")[0])
      vpn.refresh(true)
    }
  }

  Process {
    id: syncProcess
    running: false
    command: []
    stdout: StdioCollector { id: syncStdout; waitForEnd: true }
    onExited: function(exitCode) { vpn.changeEnded(); vpn.applySync(exitCode, syncStdout.text) }
  }

  Process {
    id: removeProcess
    running: false
    command: []
    stderr: StdioCollector { id: removeStderr; waitForEnd: true }
    onExited: function(exitCode) {
      vpn.changeEnded()
      if (exitCode !== 0) vpn.lastError = String(removeStderr.text || "").replace(/^vpnkit-sync:\s*/, "").trim() || "Could not remove the server."
      else vpn.message = "Server removed."
      vpn.refresh(true)
    }
  }

  Process {
    id: verifyProcess
    running: false
    command: []
    stdout: StdioCollector { id: verifyStdout; waitForEnd: true }
    onExited: function(exitCode) { vpn.applyVerify(verifyStdout.text) }
  }

  Deadline { process: statusProcess; seconds: vpn.statusSecs }
  Deadline { process: actionProcess; seconds: vpn.switchSecs }
  Deadline { process: torrentProcess; seconds: vpn.switchSecs }
  Deadline { process: directProcess; seconds: vpn.directSecs }
  Deadline { process: sshProcess; seconds: vpn.directSecs }
  Deadline { process: pickProcess; seconds: vpn.pickSecs }
  Deadline { process: syncProcess; seconds: vpn.syncSecs }
  Deadline { process: removeProcess; seconds: vpn.syncSecs }
  Deadline { process: verifyProcess; seconds: vpn.verifySecs }

  Timer {
    id: setupTimeout
    interval: 15 * 60 * 1000
    onTriggered: vpn.settingUp = false
  }

  onVersionChanged: if (settingUp && version === kitVersion) {
    settingUp = false
    message = "Setup finished."
  }

  Timer {
    interval: vpn.refreshIntervalSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: vpn.refresh(false)
  }

  // `blocked` and `torrentDown` become alarms only after holding still for
  // settleMs with no command running. The timer runs while the state is up and
  // unconfirmed and re-checks on every tick, so a drop that begins during a
  // switch is still reported once the switch is over.
  Timer {
    interval: vpn.settleMs
    repeat: true
    running: vpn.blocked && !vpn.blockedSteady
    onTriggered: if (vpn.blocked && !vpn.settling) vpn.blockedSteady = true
  }

  Timer {
    interval: vpn.settleMs
    repeat: true
    running: vpn.torrentDown && !vpn.torrentDownSteady
    onTriggered: if (vpn.torrentDown && !vpn.settling) vpn.torrentDownSteady = true
  }

  Timer {
    id: disarmTimer
    interval: 3000
    onTriggered: vpn.armedRemove = ""
  }

  Timer {
    interval: 500
    running: vpn.danger || vpn.ffDanger
    repeat: true
    onTriggered: vpn.blinkOn = !vpn.blinkOn
    onRunningChanged: if (!running) vpn.blinkOn = true
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: vpn.bar
    text: vpn.barText
    active: vpn.alert
    dimmed: (vpn.danger || vpn.ffDanger) && !vpn.blinkOn
    // Tooltip suppressed because the panel is the detail view.
    tooltipText: ""
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) vpn.quickToggle()
      else if (buttonCode === Qt.MiddleButton) vpn.refresh(true)
      else vpn.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: vpn
    bar: vpn.bar
    open: vpn.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(360))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(860))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (dy !== 0) vpn.moveCursor(dy)
        else if (dx < 0) vpn.setTab("regular")
        else if (dx > 0) vpn.setTab("torrents")
      }
      onActivateRequested: vpn.activateCursor()
      onCloseRequested: vpn.close()
      onDeleteRequested: vpn.deleteAtCursor()
      onTabRequested: function(direction) { vpn.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "r" || t === "R") vpn.sync()
        else if (t === "o" || t === "O") vpn.switchTo("off")
        else if (t === "c" || t === "C") vpn.copy(vpn.externalIp)
        else if (t === "v" || t === "V") vpn.verify()
        else if ((t === "a" || t === "A") && vpn.showAi) vpn.troubleshoot()
        else if (t === "t" || t === "T") vpn.setTab(vpn.tab === "regular" ? "torrents" : "regular")
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          PanelHero {
            id: hero
            width: parent.width
            title: vpn.heroTitle
            meta: vpn.heroMeta
            detail: vpn.installed ? vpn.regularText : ""
            foreground: vpn.foreground
            fontFamily: vpn.fontFamily
            iconOpacity: vpn.desktopVpn || vpn.blocked || !vpn.installed ? 1.0 : 0.5
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: vpn.regularGlyph
                color: vpn.blocked || vpn.unguarded ? vpn.urgent : vpn.foreground
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: vpn.message !== ""
            width: parent.width
            text: vpn.message
            color: vpn.dim
            font.family: vpn.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Text {
            textFormat: Text.PlainText
            visible: vpn.lastError !== ""
            width: parent.width
            text: vpn.lastError
            color: vpn.urgent
            font.family: vpn.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          ChoiceRow {
            visible: vpn.needsSetup
            width: parent.width
            rowIndex: vpn.setupIndex
            glyph: vpn.gWrench
            title: vpn.settingUp ? "Setting up" : (vpn.installed ? "Update the system part" : "Finish setup")
            subtitle: vpn.installed
              ? "The widget was updated; the helpers need to match. Asks for your password"
              : "Installs the kill switch and helpers. Asks for your password once"
            isPending: vpn.settingUp
            isCurrent: true
            onChosen: vpn.runSetup()
          }

          // Torrents at a glance, under the regular-traffic header.
          RowLayout {
            visible: vpn.installed
            width: parent.width
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: vpn.danger || vpn.torrentDown ? vpn.gAlert : vpn.gTorrent
              color: vpn.danger || vpn.torrentDown ? vpn.urgent : vpn.foreground
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
              Layout.preferredWidth: Style.space(22)
              Layout.leftMargin: Style.space(6)
              Layout.alignment: Qt.AlignVCenter
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(1)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: !vpn.qbtKnown || !vpn.qbtConfigured || !vpn.qbtTunnel ? "Torrents: " + vpn.torrentTitle
                  : "Torrents: " + (vpn.qbtConn !== "" ? vpn.prettyName(vpn.qbtConn) : (vpn.qbtServer !== "" ? vpn.prettyName(vpn.qbtServer) : "tunnel up"))
                color: vpn.torrentDown ? vpn.urgent : vpn.foreground
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.body
                elide: Text.ElideRight
              }

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: (vpn.qbtTunnel && vpn.qbtIp !== "" ? vpn.qbtIp + " \u00b7 " : "") + vpn.torrentDetail
                color: vpn.danger ? vpn.urgent : vpn.dim
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }

            PanelActionButton {
              visible: vpn.qbtIp !== ""
              iconText: vpn.gCopy
              tooltipText: "Copy torrent IP"
              foreground: vpn.foreground
              fontFamily: vpn.fontFamily
              Layout.alignment: Qt.AlignVCenter
              Layout.rightMargin: Style.space(6)
              onClicked: vpn.copy(vpn.qbtIp)
            }
          }

          // The Firefox tunnel, under the torrents line, once it is set up.
          RowLayout {
            visible: vpn.installed && vpn.ffConfigured
            width: parent.width
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: vpn.ffDanger || vpn.ffDown ? vpn.gAlert : vpn.gFirefox
              color: vpn.ffDanger || vpn.ffDown ? vpn.urgent : vpn.foreground
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
              Layout.preferredWidth: Style.space(22)
              Layout.leftMargin: Style.space(6)
              Layout.alignment: Qt.AlignVCenter
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(1)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: "Firefox: " + vpn.ffTitle
                color: vpn.ffDown ? vpn.urgent : vpn.foreground
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.body
                elide: Text.ElideRight
              }

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: (vpn.ffTunnel && vpn.ffIp !== "" ? vpn.ffIp + " \u00b7 " : "") + vpn.ffDetail
                color: vpn.ffDanger ? vpn.urgent : vpn.dim
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }

            PanelActionButton {
              visible: vpn.ffIp !== ""
              iconText: vpn.gCopy
              tooltipText: "Copy Firefox IP"
              foreground: vpn.foreground
              fontFamily: vpn.fontFamily
              Layout.alignment: Qt.AlignVCenter
              Layout.rightMargin: Style.space(6)
              onClicked: vpn.copy(vpn.ffIp)
            }
          }

          // Chrome direct, under the torrents line, while it is on.
          RowLayout {
            visible: vpn.installed && vpn.directEnabled
            width: parent.width
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: vpn.directProblem ? vpn.gAlert : vpn.gDirect
              color: vpn.directProblem ? vpn.urgent : vpn.foreground
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
              Layout.preferredWidth: Style.space(22)
              Layout.leftMargin: Style.space(6)
              Layout.alignment: Qt.AlignVCenter
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(1)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: "Chrome: direct"
                color: vpn.directProblem ? vpn.urgent : vpn.foreground
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.body
                elide: Text.ElideRight
              }

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: vpn.directDetail
                color: vpn.directProblem ? vpn.urgent : vpn.dim
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }
          }

          // SSH direct, under the Chrome line, while it is on.
          RowLayout {
            visible: vpn.installed && vpn.sshEnabled
            width: parent.width
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: vpn.sshProblem ? vpn.gAlert : vpn.gDirect
              color: vpn.sshProblem ? vpn.urgent : vpn.foreground
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
              Layout.preferredWidth: Style.space(22)
              Layout.leftMargin: Style.space(6)
              Layout.alignment: Qt.AlignVCenter
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(1)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: "SSH: direct (" + vpn.sshPortsText + ")"
                color: vpn.sshProblem ? vpn.urgent : vpn.foreground
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.body
                elide: Text.ElideRight
              }

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: vpn.sshDetail
                color: vpn.sshProblem ? vpn.urgent : vpn.dim
                font.family: vpn.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }
          }

          PanelSeparator {
            visible: vpn.installed
            foreground: vpn.foreground
          }

          Column {
            visible: vpn.installed
            width: parent.width
            spacing: Style.space(10)

            // Which traffic the list below chooses a server for.
            ButtonGroup {
              anchors.horizontalCenter: parent.horizontalCenter
              focusable: false
              options: [
                { value: "regular", label: "Regular traffic", icon: vpn.gDirect,
                  tooltip: "Choose where your browser and apps go out" },
                { value: "torrents", label: "Torrents", icon: vpn.gTorrent,
                  tooltip: "Choose the server qBittorrent uses" }
              ]
              value: vpn.tab
              foreground: vpn.foreground
              fontFamily: vpn.fontFamily
              onChanged: function(v) { vpn.setTab(v) }
            }

            // Which network interface the traffic of this tab uses.
            InterfaceLine {
              width: parent.width
              name: vpn.tab === "torrents" ? vpn.torrentIf : vpn.regularIf
              detail: vpn.tab === "torrents"
                ? "Only inside the " + vpn.torrentNs + " namespace. qBittorrent only; other torrent apps cannot use it"
                : (vpn.blocked ? "Blocked by the kill switch until a server connects"
                  : (vpn.desktopVpn ? "The VPN tunnel for your browser and apps" : "Your own connection, no VPN"))
            }

            Text {
              textFormat: Text.PlainText
              width: parent.width
              visible: vpn.tab === "regular"
              text: "Picking a server turns the kill switch on. It stays on until Normal connection."
              color: vpn.dim
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.caption
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.WordWrap
            }

            Text {
              textFormat: Text.PlainText
              width: parent.width
              visible: vpn.tab === "torrents"
              text: vpn.qbtRunning ? "Close qBittorrent to change its server."
                : "One server cannot carry torrents and regular traffic at the same time."
              color: vpn.dim
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.caption
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.WordWrap
            }

            Column {
              width: parent.width
              spacing: Style.space(6)

              ChoiceRow {
                visible: vpn.tab === "regular"
                width: parent.width
                rowIndex: vpn.offIndex
                glyph: vpn.gDirect
                title: "Normal connection"
                subtitle: "No VPN, your own IP"
                isCurrent: vpn.loaded && !vpn.desktopVpn && !vpn.killswitch
                isPending: vpn.pendingTarget === "off"
                onChosen: vpn.switchTo("off")
              }

              Repeater {
                model: vpn.profiles
                ChoiceRow {
                  required property var modelData
                  required property int index
                  readonly property string profile: String(modelData)
                  readonly property bool regularHere: vpn.inRegularUse(profile)
                  readonly property bool torrentsHere: vpn.qbtConn === profile
                  // The Firefox tunnel's server: in neither tab's choice.
                  readonly property bool firefoxHere: vpn.ffConn !== "" && vpn.ffConn === profile
                  // Taken by the other tab or by Firefox: shown, labelled, not selectable.
                  readonly property bool takenElsewhere: firefoxHere || (vpn.tab === "regular" ? torrentsHere : regularHere)
                  width: parent.width
                  rowIndex: vpn.firstServerIndex + index
                  glyph: vpn.tab === "torrents" ? vpn.gTorrent : vpn.gVpn
                  title: vpn.prettyName(profile)
                  subtitle: vpn.armedRemove === profile ? "Click the trash again to delete this server"
                    : firefoxHere ? "Used for Firefox"
                    : takenElsewhere ? (vpn.tab === "regular" ? "Used for torrents" : "Carries your regular traffic")
                    : (vpn.tab === "regular" && vpn.blocked && vpn.wanted === profile) ? "Down, traffic blocked. Click to retry"
                    : profile
                  isCurrent: vpn.tab === "regular" ? (vpn.desktopVpn && vpn.conn === profile) : torrentsHere
                  isPending: vpn.tab === "regular" ? vpn.pendingTarget === profile : vpn.pendingTorrent === profile
                  opacity: takenElsewhere ? 0.55 : 1.0
                  badge: firefoxHere ? vpn.gFirefox : (takenElsewhere ? (vpn.tab === "regular" ? vpn.gTorrent : vpn.gVpn) : "")
                  actionGlyph: regularHere || torrentsHere || firefoxHere ? "" : vpn.gTrash
                  actionTooltip: "Delete this server"
                  actionUrgent: true
                  onChosen: vpn.pickServer(profile)
                  onActionChosen: vpn.requestRemove(profile)
                }
              }

              ChoiceRow {
                width: parent.width
                rowIndex: vpn.refreshIndex
                glyph: vpn.gFolder
                title: vpn.syncing ? "Importing"
                  : (vpn.inbox > 0 ? "Import " + vpn.inbox + (vpn.inbox === 1 ? " new config" : " new configs") : "Refresh servers")
                subtitle: vpn.profiles.length === 0 && vpn.inbox === 0
                  ? "Put WireGuard .conf files in " + vpn.folderShort + " first"
                  : "Reads " + vpn.folderShort
                isPending: vpn.syncing
                isCurrent: vpn.inbox > 0
                actionGlyph: vpn.gFolder
                actionTooltip: "Open the folder"
                onChosen: vpn.sync()
                onActionChosen: vpn.openFolder()
              }

              ChoiceRow {
                width: parent.width
                rowIndex: vpn.pickIndex
                glyph: vpn.gFilePlus
                title: "Import from files"
                subtitle: "Choose .conf files, for example in Downloads"
                onChosen: vpn.pickFiles()
              }
            }
          }

          PanelSeparator {
            visible: vpn.installed
            foreground: vpn.foreground
          }

          Column {
            visible: vpn.installed
            width: parent.width
            spacing: Style.space(6)

            ChoiceRow {
              visible: vpn.qbtConfigured
              width: parent.width
              rowIndex: vpn.launchIndex
              glyph: vpn.gMagnet
              title: vpn.qbtRunning ? "qBittorrent is open" : "Open qBittorrent"
              subtitle: vpn.qbtTunnel ? "Always starts inside the tunnel" : "Refuses to start while the tunnel is down"
              enabled: vpn.qbtTunnel && !vpn.qbtRunning
              opacity: enabled ? 1.0 : 0.55
              onChosen: vpn.launchQbt()
            }

            ChoiceRow {
              width: parent.width
              rowIndex: vpn.verifyIndex
              glyph: vpn.gShield
              title: vpn.verifying ? "Checking" : "Check for leaks"
              subtitle: vpn.verifying ? "Takes about twenty seconds"
                : (vpn.verifySummary !== "" ? vpn.verifySummary
                  : "Routes, DNS, IPv6, kill switch, torrent tunnel" + (vpn.ffConfigured ? ", Firefox tunnel" : ""))
              isPending: vpn.verifying
              actionGlyph: vpn.reportDir !== "" ? vpn.gFolder : ""
              actionTooltip: "Open the saved reports"
              onChosen: vpn.verify()
              onActionChosen: vpn.openReports()
            }

            Text {
              textFormat: Text.PlainText
              visible: vpn.verifyFailures.length > 0
              width: parent.width
              text: vpn.verifyFailures.join("\n")
              color: vpn.urgent
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Text {
              textFormat: Text.PlainText
              visible: vpn.lastReport !== "" && !vpn.verifying
              width: parent.width
              leftPadding: Style.space(36)
              text: "Report saved in " + vpn.homeShort(vpn.reportDir !== "" ? vpn.reportDir : vpn.lastReport.replace(/\/[^\/]*$/, ""))
                + ". To share it, use latest-redacted.txt: addresses and keys are masked."
              color: vpn.dim
              font.family: vpn.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            ChoiceRow {
              visible: vpn.showAi
              width: parent.width
              rowIndex: vpn.aiIndex
              glyph: vpn.gRobot
              title: "Troubleshoot with AI"
              subtitle: vpn.aiAgent !== "" ? "Opens " + vpn.aiAgent + " with what went wrong. It asks before changing anything."
                : "Choose an AI agent first (Omarchy menu: Setup, Defaults, Agent)"
              onChosen: vpn.troubleshoot()
            }

            ChoiceRow {
              visible: vpn.showDirect
              width: parent.width
              rowIndex: vpn.directIndex
              glyph: vpn.gDirect
              title: "Chrome uses your own IP"
              subtitle: vpn.switchingDirect ? "Switching"
                : (vpn.directEnabled ? "Only Chrome skips the VPN. Close Chrome to turn this off"
                  : "Keeps Chrome off the VPN, everything else follows the bar")
              isPending: vpn.switchingDirect
              toggle: vpn.directEnabled ? 1 : 0
              onChosen: vpn.setDirect(!vpn.directEnabled)
            }

            ChoiceRow {
              visible: vpn.installed
              width: parent.width
              rowIndex: vpn.sshIndex
              glyph: vpn.gDirect
              title: "SSH uses your own IP"
              subtitle: vpn.switchingSsh ? "Switching"
                : (vpn.sshEnabled ? "New connections to " + vpn.sshPortsText + " skip the VPN"
                  : "Keeps ssh, scp and git over ssh off the VPN, everything else follows the bar")
              isPending: vpn.switchingSsh
              toggle: vpn.sshEnabled ? 1 : 0
              onChosen: vpn.setSsh(!vpn.sshEnabled)
            }

            ChoiceRow {
              width: parent.width
              rowIndex: vpn.ipsIndex
              glyph: vpn.showIps ? vpn.gEye : vpn.gEyeOff
              title: "Show IP addresses in the bar"
              subtitle: vpn.showIps ? "Icons and both addresses" : "Only the icons"
              toggle: vpn.showIps ? 1 : 0
              onChosen: vpn.setShowIps(!vpn.showIps)
            }
          }
        }
      }
    }
  }

  // The backstop for a command's deadline (see bounded()): stops the process
  // five seconds after timeout(1) should have ended it. Stopping it sends
  // TERM to timeout(1), which passes it on to the command's process group.
  component Deadline: Timer {
    property var process: null
    property int seconds: 60
    interval: (seconds + 5) * 1000
    running: process !== null && process.running
    onTriggered: if (process && process.running) process.running = false
  }

  component InterfaceLine: RowLayout {
    id: ifLine
    property string name: ""
    property string detail: ""
    visible: name !== ""
    spacing: Style.space(8)

    Text {
      textFormat: Text.PlainText
      text: vpn.gLan
      color: vpn.dim
      font.family: vpn.fontFamily
      font.pixelSize: Style.font.body
      horizontalAlignment: Text.AlignHCenter
      Layout.preferredWidth: Style.space(22)
      Layout.leftMargin: Style.space(6)
      Layout.alignment: Qt.AlignVCenter
    }

    ColumnLayout {
      Layout.fillWidth: true
      spacing: Style.space(1)

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: "Interface: " + ifLine.name
        color: vpn.foreground
        font.family: vpn.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: ifLine.detail
        color: vpn.dim
        font.family: vpn.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
      }
    }

    PanelActionButton {
      iconText: vpn.gCopy
      tooltipText: "Copy interface name"
      foreground: vpn.foreground
      fontFamily: vpn.fontFamily
      Layout.alignment: Qt.AlignVCenter
      Layout.rightMargin: Style.space(6)
      onClicked: vpn.copy(ifLine.name)
    }
  }

  component ChoiceRow: CursorSurface {
    id: choice

    property int rowIndex: 0
    property string glyph: ""
    property string title: ""
    property string subtitle: ""
    property bool isCurrent: false
    property bool isPending: false
    // Optional small button at the right edge (delete a server, open folder).
    property string badge: ""
    property string actionGlyph: ""
    property string actionTooltip: ""
    property bool actionUrgent: false
    // -1: no switch; 0 / 1: an on/off switch at the right edge (display only,
    // the row takes the click).
    property int toggle: -1

    signal chosen()
    signal actionChosen()

    hasCursor: vpn.cursorActive && vpn.cursorIndex === rowIndex
    current: isCurrent || isPending
    foreground: vpn.foreground
    fill: vpn.hoverFill
    currentFill: vpn.selectedFill
    implicitHeight: choiceInner.implicitHeight + Style.spacing.xl

    Row {
      id: choiceInner
      anchors.left: parent.left
      anchors.right: actionButton.visible ? actionButton.left : (toggleSwitch.visible ? toggleSwitch.left : parent.right)
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(6)
      anchors.rightMargin: Style.space(6)
      spacing: Style.space(8)

      Text {
        id: choiceGlyph
        textFormat: Text.PlainText
        text: choice.isPending ? vpn.gBusy : (choice.isCurrent && choice.glyph !== vpn.gFolder && choice.glyph !== vpn.gWrench ? vpn.gCheck : choice.glyph)
        color: choice.isCurrent || choice.isPending ? vpn.foreground : vpn.dim
        font.family: vpn.fontFamily
        font.pixelSize: Style.font.body
        width: Style.space(22)
        horizontalAlignment: Text.AlignHCenter
        anchors.verticalCenter: parent.verticalCenter

        NumberAnimation on rotation {
          running: choice.isPending
          from: 0
          to: 360
          duration: 900
          loops: Animation.Infinite
        }

        onRotationChanged: if (!choice.isPending && rotation !== 0) rotation = 0
      }

      Column {
        width: parent.width - Style.space(30)
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          width: parent.width
          text: choice.title + (choice.badge !== "" ? "  " + choice.badge : "")
          color: vpn.foreground
          font.family: vpn.fontFamily
          font.pixelSize: Style.font.body
          font.bold: choice.isCurrent
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          width: parent.width
          text: choice.subtitle
          visible: text !== ""
          color: vpn.dim
          font.family: vpn.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }
    }

    ToggleSwitch {
      id: toggleSwitch
      visible: choice.toggle >= 0
      checked: choice.toggle === 1
      interactive: false
      foreground: vpn.foreground
      anchors.right: parent.right
      anchors.rightMargin: Style.space(6)
      anchors.verticalCenter: parent.verticalCenter
    }

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: choice.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      onEntered: vpn.setCursor(choice.rowIndex)
      onClicked: choice.chosen()
    }

    // Declared after the row's MouseArea so it sits on top and takes its own clicks.
    PanelActionButton {
      id: actionButton
      visible: choice.actionGlyph !== ""
      anchors.right: parent.right
      anchors.rightMargin: Style.space(6)
      anchors.verticalCenter: parent.verticalCenter
      iconText: choice.actionGlyph
      tooltipText: choice.actionTooltip
      foreground: vpn.foreground
      hoverColor: choice.actionUrgent ? vpn.urgent : vpn.foreground
      fontFamily: vpn.fontFamily
      onClicked: choice.actionChosen()
    }
  }
}
