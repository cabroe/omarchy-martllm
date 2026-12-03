import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "martllm.usage"
  ipcTarget: "martllm.usage"
  manageIpc: false

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  readonly property string scriptPath: String(Qt.resolvedUrl("scripts/martllm_fetch.py")).replace(/^file:\/\//, "")
  readonly property bool vertical: bar ? bar.vertical : false
  readonly property int barSize: bar ? bar.barSize : Style.bar.sizeHorizontal
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.48)
  readonly property color subtleFill: Style.normalFillFor(foreground, accent)
  readonly property color subtleBorder: Style.normalBorderFor(foreground, accent)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // Settings from shell.json (defined in manifest.json barWidget.schema)
  readonly property bool autoRefreshEnabled: setting("autoRefresh", true) === true
  readonly property int refreshMinutes: Math.max(1, Math.min(60, parseInt(setting("refreshMinutes", 5), 10) || 5))
  readonly property string barDisplayMode: Model.validBarDisplay(setting("barDisplay", "balance"))
  readonly property real lowBalanceThreshold: Math.max(0, Number(setting("lowBalanceThreshold", 2)) || 0)
  readonly property string configuredTimezone: String(setting("timezone", "") || "").trim()
  readonly property string configuredKeyFile: String(setting("apiKeyFile", "") || "").trim()

  // Live plugin state
  property int periodDays: Model.validPeriodDays(setting("defaultPeriod", "30"))
  property string activeTab: "models"     // "models" | "breakdown" | "performance"
  property string chartMetric: "spend"    // "spend" | "requests"
  property bool loading: false
  property bool editingKey: false
  property bool savingKey: false
  property string keyActionError: ""

  property var balance: null
  property var analytics: null
  property var runwayDays: null
  property string keySource: ""
  property bool hasSavedKey: false
  property string errorCode: ""
  property string errorMessage: ""
  property double fetchedAtSec: 0
  property double nowMs: Date.now()

  readonly property bool hasKey: keySource !== "" || hasSavedKey || errorCode !== "missing_key"
  readonly property bool lowBalance: Model.isLowBalance(balance, lowBalanceThreshold)
  readonly property bool hasAnyData: balance !== null || analytics !== null

  readonly property string barText: Model.barLabel(balance, analytics, barDisplayMode, Commons.I18n.formatNumber)
  readonly property string barTooltip: Model.buildBarTooltip(balance, analytics, periodDays, strings.t, Commons.I18n.formatNumber)

  readonly property var totals: analytics ? analytics.totals : null
  readonly property var previous: analytics ? analytics.previous : null
  readonly property var spendDelta: totals ? Model.computeDelta(totals.costUsd, previous ? previous.costUsd : 0, Commons.I18n.formatNumber) : ({ direction: "flat", text: "", pct: 0 })
  readonly property var seriesPoints: analytics ? analytics.series : []
  readonly property real seriesPeakValue: Model.seriesMax(seriesPoints, chartMetric)

  readonly property string statusSubtitle: {
    if (loading && !hasAnyData) return strings.t("header.subtitleLoading")
    if (errorCode === "missing_key" && !hasAnyData) return strings.t("header.subtitleNoKey")
    var age = Model.formatRelativeAge(fetchedAtSec, nowMs, strings.t, strings.tn, Commons.I18n.formatNumber)
    if (errorCode !== "" && hasAnyData && age !== "")
      return strings.t("header.subtitleStale").arg(age)
    if (age !== "")
      return strings.t("header.subtitleUpdated").arg(age)
    return strings.t("header.subtitleReady")
  }

  readonly property string localizedError: {
    if (errorCode === "") return ""
    if (errorCode === "missing_key") return strings.t("error.missingKey")
    if (errorCode === "invalid_api_key" || errorCode === "http_401") return strings.t("error.invalidKey")
    if (errorCode === "rate_limited" || errorCode === "http_429") return strings.t("error.rateLimited")
    if (errorCode === "network_error" || errorCode === "timeout") return strings.t("error.network").arg(errorMessage || errorCode)
    return strings.t("error.generic").arg(errorMessage || errorCode)
  }

  readonly property string keySourceLabel: {
    if (keySource === "plugin") return strings.t("key.sourcePlugin")
    if (keySource === "env") return strings.t("key.sourceEnv")
    if (keySource === "cli") return strings.t("key.sourceCli")
    if (keySource === "file") return strings.t("key.sourceFile")
    return strings.t("key.sourceNone")
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight
  readonly property real openPanelIndicatorWidth: pillRow.implicitWidth
  readonly property real openPanelIndicatorHeight: Math.max(Style.space(10), Math.round(Style.bar.iconSlot * 0.55))

  function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)) }

  function formatUsd(value, compact) {
    return Model.formatUsd(value, Commons.I18n.formatNumber, compact === true)
  }

  function formatCount(value) {
    return Model.formatCompactCount(value, Commons.I18n.formatNumber)
  }

  function formatPct(ratio, decimals) {
    return Model.formatPercent(ratio, Commons.I18n.formatNumber, decimals)
  }

  function formatSeriesBucketLabel(unixSec) {
    var locale = Qt.locale(Commons.I18n.formatLocale)
    var dt = new Date(unixSec * 1000)
    if (periodDays <= 2) return dt.toLocaleTimeString(locale, "HH:mm")
    return dt.toLocaleDateString(locale, Locale.ShortFormat)
  }

  function formatSeriesTooltip(point) {
    if (!point) return ""
    return Model.sanitizePlainText(
      strings.t("chart.barTooltip")
        .arg(formatSeriesBucketLabel(point.t))
        .arg(formatUsd(point.costUsd, false))
        .arg(formatCount(point.requests))
        .arg(formatCount(point.tokens)),
      Model.MAX_MESSAGE_LEN
    )
  }

  function setPeriod(days) {
    var next = Model.validPeriodDays(days)
    if (next === periodDays) return
    periodDays = next
    refresh(true)
  }

  function cycleTab(delta) {
    var tabs = ["models", "breakdown", "performance"]
    var idx = tabs.indexOf(activeTab)
    if (idx < 0) idx = 0
    activeTab = tabs[clamp(idx + delta, 0, tabs.length - 1)]
  }

  function openKeyDrawer() {
    editingKey = true
    keyActionError = ""
    Qt.callLater(function() {
      var input = panel.loadedContent ? panel.loadedContent.keyField : null
      if (input) {
        input.text = ""
        input.forceActiveFocus()
      }
    })
  }

  function closeKeyDrawer() {
    editingKey = false
    keyActionError = ""
    var input = panel.loadedContent ? panel.loadedContent.keyField : null
    if (input) input.text = ""
    Qt.callLater(function() {
      if (panel.loadedContent) panel.loadedContent.forceActiveFocus()
    })
  }

  function saveApiKey() {
    var input = panel.loadedContent ? panel.loadedContent.keyField : null
    if (!input || savingKey) return
    var candidate = String(input.text || "").trim()
    if (!candidate) {
      keyActionError = strings.t("error.missingKey")
      return
    }
    savingKey = true
    keyActionError = ""
    saveKeyProc.pendingSecret = candidate
    input.text = ""
    saveKeyProc.command = ["python3", "-B", root.scriptPath, "save-key"]
    saveKeyProc.running = true
  }

  function clearApiKey() {
    if (savingKey) return
    savingKey = true
    keyActionError = ""
    clearKeyProc.command = ["python3", "-B", root.scriptPath, "clear-key"]
    clearKeyProc.running = true
  }

  function openDashboard() {
    openUrlProc.command = ["xdg-open", "https://martllm.com/dashboard/analytics"]
    openUrlProc.running = true
  }

  function refresh(force) {
    if (fetchProc.running) {
      if (force) pendingForceRefresh = true
      return
    }
    pendingForceRefresh = false
    loading = true
    var cmd = [
      "python3", "-B", root.scriptPath, "fetch",
      "--days", String(root.periodDays),
      "--split", "model"
    ]
    if (root.configuredTimezone !== "") {
      cmd.push("--tz")
      cmd.push(root.configuredTimezone)
    }
    if (root.configuredKeyFile !== "") {
      cmd.push("--key-file")
      cmd.push(root.configuredKeyFile)
    }
    fetchProc.command = cmd
    fetchProc.running = true
  }

  property bool pendingForceRefresh: false

  function stateJson() {
    return JSON.stringify({
      periodDays: root.periodDays,
      keySource: root.keySource,
      hasSavedKey: root.hasSavedKey,
      lowBalance: root.lowBalance,
      fetchedAt: root.fetchedAtSec,
      errorCode: root.errorCode,
      balance: root.balance,
      totals: root.totals,
      runwayDays: root.runwayDays
    })
  }

  onOpenedChanged: {
    if (opened) {
      nowMs = Date.now()
      var staleSec = fetchedAtSec > 0 ? ((nowMs / 1000) - fetchedAtSec) : 9999
      if (!hasAnyData || staleSec > 30) refresh(false)
    } else if (editingKey) {
      editingKey = false
      keyActionError = ""
    }
  }

  onConfiguredKeyFileChanged: refresh(true)
  onConfiguredTimezoneChanged: refresh(true)

  Component.onCompleted: refresh(false)

  // Periodic background refresh — explicitly controlled by the user's autoRefresh setting.
  Timer {
    id: refreshTimer
    interval: root.refreshMinutes * 60 * 1000
    running: root.autoRefreshEnabled
    repeat: true
    onTriggered: root.refresh(false)
  }

  // Keep relative "Updated Xm ago" timestamps fresh while the panel is open.
  Timer {
    interval: 15000
    running: root.opened
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  Process {
    id: fetchProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.loading = false
        var parsed = Model.parseFetchResponse(text)
        root.keySource = parsed.keySource
        root.hasSavedKey = parsed.hasSavedKey
        root.errorCode = parsed.errorCode
        root.errorMessage = parsed.error

        if (parsed.balance !== null) root.balance = parsed.balance
        if (parsed.analytics !== null) root.analytics = parsed.analytics
        if (parsed.balance !== null || parsed.analytics !== null) {
          root.runwayDays = parsed.runwayDays
          root.fetchedAtSec = parsed.fetchedAt > 0 ? parsed.fetchedAt : Math.floor(Date.now() / 1000)
          root.nowMs = Date.now()
        }

        if (parsed.errorCode === "missing_key" && !root.hasAnyData && root.opened) {
          root.editingKey = true
        }

        if (root.pendingForceRefresh) {
          Qt.callLater(function() { root.refresh(false) })
        }
      }
    }
    onExited: function(exitCode) {
      if (exitCode !== 0 && root.loading) {
        root.loading = false
        root.errorCode = "helper_failed"
        root.errorMessage = "Helper exited with status " + exitCode
      }
    }
  }

  // API key travels over stdin only — never in process argv.
  Process {
    id: saveKeyProc
    property string pendingSecret: ""
    stdinEnabled: true
    onStarted: {
      write(pendingSecret + "\n")
      pendingSecret = ""
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.savingKey = false
        try {
          var res = JSON.parse(String(text || "{}"))
          if (res.ok === true) {
            root.hasSavedKey = true
            root.keySource = "plugin"
            root.errorCode = ""
            root.errorMessage = ""
            root.closeKeyDrawer()
            root.refresh(true)
          } else {
            root.keyActionError = Model.sanitizePlainText(res.error || "Could not save key", Model.MAX_MESSAGE_LEN)
          }
        } catch (e) {
          root.keyActionError = "Could not save key"
        }
      }
    }
    onExited: function(exitCode) {
      if (exitCode !== 0 && root.savingKey) {
        root.savingKey = false
        root.keyActionError = "Could not save key"
      }
    }
  }

  Process {
    id: clearKeyProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.savingKey = false
        root.hasSavedKey = false
        root.balance = null
        root.analytics = null
        root.runwayDays = null
        root.fetchedAtSec = 0
        root.refresh(true)
      }
    }
    onExited: function(exitCode) {
      if (exitCode !== 0 && root.savingKey) root.savingKey = false
    }
  }

  Process {
    id: openUrlProc
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { root.refresh(true); return "ok" }
    function state(): string { return root.stateJson() }
  }

  // ---- Bar widget pill (adapts cleanly to horizontal & vertical bars) ----
  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    labelVisible: false
    hasVisualContent: true
    active: root.lowBalance
    tooltipText: root.opened ? "" : root.barTooltip
    fixedWidth: root.vertical ? -1 : Math.max(Style.bar.iconSlot, pillRow.implicitWidth + Style.space(12))
    fixedHeight: root.vertical ? Style.bar.iconSlot : -1

    onPressed: function(btn) {
      if (btn === Qt.MiddleButton) root.refresh(true)
      else if (btn === Qt.RightButton) root.openDashboard()
      else root.toggle()
    }

    Row {
      id: pillRow
      anchors.horizontalCenter: parent.horizontalCenter
      anchors.verticalCenter: parent.verticalCenter
      height: parent.height
      spacing: Style.space(5)
      scale: button.pressScale

      MartLlmIcon {
        anchors.verticalCenter: parent.verticalCenter
        iconSize: Style.bar.iconSize + 2
        color: root.lowBalance ? root.urgent : button.foreground
        badgeColor: root.urgent
        warning: root.lowBalance || (root.errorCode === "invalid_api_key")
      }

      PlainText {
        visible: !root.vertical && root.barText !== ""
        anchors.verticalCenter: parent.verticalCenter
        anchors.verticalCenterOffset: Math.max(2, Math.round(Style.spaceReal(2)))
        text: root.barText
        color: root.lowBalance ? root.urgent : button.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: root.lowBalance
        renderType: Text.NativeRendering
      }
    }
  }

  // ---- Popup detail panel ----
  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    centerOnBar: false
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(440))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(680))

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias keyField: apiKeyInput
      implicitHeight: mainColumn.implicitHeight
      anchors.fill: parent
      blocked: root.editingKey

      onCloseRequested: {
        if (root.editingKey) root.closeKeyDrawer()
        else root.close()
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (dx !== 0) {
          root.cycleTab(dx)
        } else if (dy !== 0 && scrollArea.contentItem) {
          var flick = scrollArea.contentItem
          if (flick.contentHeight > flick.height) {
            flick.contentY = root.clamp(flick.contentY + dy * Style.space(48), 0, flick.contentHeight - flick.height)
          }
        }
      }
      onTextKey: function(t) {
        if (t === "r" || t === "R") root.refresh(true)
        else if (t === "a" || t === "A") {
          if (root.editingKey) root.closeKeyDrawer()
          else root.openKeyDrawer()
        } else if (t === "d" || t === "D") root.openDashboard()
        else if (t === "m" || t === "M") root.chartMetric = (root.chartMetric === "spend" ? "requests" : "spend")
        else if (t === "1") root.setPeriod(1)
        else if (t === "2") root.setPeriod(7)
        else if (t === "3") root.setPeriod(30)
        else if (t === "4") root.setPeriod(90)
      }

      ScrollView {
        id: scrollArea
        anchors.fill: parent
        clip: true
        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
        ScrollBar.vertical.policy: mainColumn.implicitHeight > height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        Binding {
          target: scrollArea.contentItem
          property: "interactive"
          value: mainColumn.implicitHeight > scrollArea.height
        }

        Column {
          id: mainColumn
          width: scrollArea.availableWidth
          spacing: Style.space(12)

          // ---------- Header ----------
          Item {
            width: parent.width
            implicitHeight: Math.max(headerLeft.implicitHeight, headerActions.implicitHeight)

            Row {
              id: headerLeft
              anchors.left: parent.left
              anchors.right: headerActions.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(10)

              MartLlmIcon {
                anchors.verticalCenter: parent.verticalCenter
                iconSize: Style.space(22)
                color: root.lowBalance ? root.urgent : root.foreground
                badgeColor: root.urgent
                warning: root.lowBalance
              }

              Column {
                width: Math.max(0, parent.width - Style.space(32))
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(1)

                PlainText {
                  text: "MartLLM"
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.title
                  font.bold: true
                  elide: Text.ElideRight
                  width: parent.width
                }

                PlainText {
                  text: root.statusSubtitle
                  color: root.errorCode !== "" ? root.urgent : root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  width: parent.width
                }
              }
            }

            Row {
              id: headerActions
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(4)

              PanelActionButton {
                iconText: root.loading ? "󰦖" : "󰑐"
                tooltipText: strings.t("header.refreshTooltip")
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: !root.loading
                onClicked: root.refresh(true)
              }

              PanelActionButton {
                iconText: "󰌋"
                tooltipText: strings.t("header.keyTooltip")
                foreground: root.editingKey ? root.accent : root.foreground
                fontFamily: root.fontFamily
                onClicked: root.editingKey ? root.closeKeyDrawer() : root.openKeyDrawer()
              }

              PanelActionButton {
                iconText: "󰏌"
                tooltipText: strings.t("header.dashboardTooltip")
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: root.openDashboard()
              }
            }
          }

          // ---------- Inline API Key Configuration Drawer ----------
          BorderSurface {
            visible: root.editingKey
            width: parent.width
            implicitHeight: keyDrawerCol.implicitHeight + Style.space(20)
            radius: Style.cornerRadius
            color: root.subtleFill
            borderSpec: Border.controlSpec("normal", root.foreground, root.accent)

            Column {
              id: keyDrawerCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(10)
              spacing: Style.space(8)

              PanelSectionHeader {
                text: strings.t("key.title")
                foreground: root.foreground
                fontFamily: root.fontFamily
              }

              PlainText {
                width: parent.width
                text: strings.t("key.hint")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WordWrap
              }

              PlainText {
                width: parent.width
                text: root.keySourceLabel
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              TextField {
                id: apiKeyInput
                width: parent.width
                password: true
                enabled: !root.savingKey
                placeholderText: strings.t("key.placeholder")
                foreground: root.foreground
                accent: root.accent
                font.family: root.fontFamily

                Keys.onPressed: function(event) {
                  if (event.key === Qt.Key_Escape) {
                    root.closeKeyDrawer()
                    event.accepted = true
                  } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                    root.saveApiKey()
                    event.accepted = true
                  }
                }
              }

              PlainText {
                visible: root.keyActionError !== ""
                width: parent.width
                text: root.keyActionError
                color: root.urgent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }

              Row {
                spacing: Style.space(6)

                Button {
                  text: strings.t("key.save")
                  bordered: true
                  selected: true
                  enabled: !root.savingKey
                  foreground: root.foreground
                  accent: root.accent
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onClicked: root.saveApiKey()
                }

                Button {
                  visible: root.hasSavedKey
                  text: strings.t("key.clear")
                  bordered: true
                  enabled: !root.savingKey
                  foreground: root.urgent
                  accent: root.urgent
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onClicked: root.clearApiKey()
                }

                Button {
                  text: strings.t("key.cancel")
                  bordered: true
                  foreground: root.foreground
                  accent: root.accent
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onClicked: root.closeKeyDrawer()
                }
              }
            }
          }

          // ---------- Error / Warning Banner ----------
          BorderSurface {
            visible: root.localizedError !== "" && !(root.errorCode === "missing_key" && root.editingKey)
            width: parent.width
            implicitHeight: errRow.implicitHeight + Style.space(14)
            radius: Style.cornerRadius
            color: Util.alpha(root.urgent, 0.10)
            borderSpec: Border.flat(Util.alpha(root.urgent, 0.45), 1)

            Row {
              id: errRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.margins: Style.space(8)
              spacing: Style.space(8)

              PlainText {
                text: root.localizedError
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WordWrap
                width: parent.width - (fixKeyBtn.visible ? fixKeyBtn.implicitWidth + Style.space(8) : 0)
                anchors.verticalCenter: parent.verticalCenter
              }

              Button {
                id: fixKeyBtn
                visible: root.errorCode === "missing_key" || root.errorCode === "invalid_api_key" || root.errorCode === "http_401"
                text: strings.t("key.save")
                bordered: true
                foreground: root.foreground
                accent: root.accent
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                anchors.verticalCenter: parent.verticalCenter
                onClicked: root.openKeyDrawer()
              }
            }
          }

          // ---------- Balance Hero Card ----------
          BorderSurface {
            visible: root.balance !== null
            width: parent.width
            implicitHeight: balanceCol.implicitHeight + Style.space(20)
            radius: Style.cornerRadius
            color: root.lowBalance ? Util.alpha(root.urgent, 0.09) : root.subtleFill
            borderSpec: root.lowBalance
              ? Border.flat(Util.alpha(root.urgent, 0.55), 1)
              : Border.controlSpec("normal", root.foreground, root.accent)

            Column {
              id: balanceCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(10)
              spacing: Style.space(6)

              Item {
                width: parent.width
                implicitHeight: Math.max(balLabel.implicitHeight, runwayLabel.implicitHeight)

                PanelSectionHeader {
                  id: balLabel
                  text: strings.t("balance.label")
                  foreground: root.lowBalance ? root.urgent : root.foreground
                  fontFamily: root.fontFamily
                  anchors.left: parent.left
                  anchors.verticalCenter: parent.verticalCenter
                }

                PlainText {
                  id: runwayLabel
                  visible: text !== ""
                  text: Model.formatRunway(root.runwayDays, strings.t, strings.tn, Commons.I18n.formatNumber)
                  color: root.lowBalance ? root.urgent : root.accent
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              Item {
                width: parent.width
                implicitHeight: Math.max(balHeroVal.implicitHeight, balMetaCol.implicitHeight)

                PlainText {
                  id: balHeroVal
                  text: root.balance ? root.formatUsd(root.balance.availableUsd, false) : "\u2014"
                  color: root.lowBalance ? root.urgent : root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.display
                  font.bold: true
                  anchors.left: parent.left
                  anchors.verticalCenter: parent.verticalCenter
                }

                Column {
                  id: balMetaCol
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(2)

                  PlainText {
                    anchors.right: parent.right
                    text: root.balance ? strings.t("balance.total").arg(root.formatUsd(root.balance.balanceUsd, false)) : ""
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  PlainText {
                    visible: root.balance !== null && root.balance.heldUsd > 0
                    anchors.right: parent.right
                    text: root.balance ? strings.t("balance.held").arg(root.formatUsd(root.balance.heldUsd, false)) : ""
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  PlainText {
                    visible: root.lowBalance
                    anchors.right: parent.right
                    text: strings.t("balance.lowWarning")
                    color: root.urgent
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }
                }
              }
            }
          }

          // ---------- Period Switcher ----------
          Item {
            visible: root.hasKey || root.hasAnyData
            width: parent.width
            implicitHeight: periodGroup.implicitHeight

            ButtonGroup {
              id: periodGroup
              anchors.left: parent.left
              focusable: false
              foreground: root.foreground
              accent: root.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.caption
              value: String(root.periodDays)
              options: [
                { value: "1", label: strings.t("period.1") },
                { value: "7", label: strings.t("period.7") },
                { value: "30", label: strings.t("period.30") },
                { value: "90", label: strings.t("period.90") }
              ]
              onChanged: function(val) { root.setPeriod(val) }
            }

            PlainText {
              visible: root.analytics !== null && root.analytics.limited === true
              text: "●"
              color: root.accent
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter

              MouseArea {
                id: limitedMouse
                anchors.fill: parent
                hoverEnabled: true
              }

              PanelToolTip {
                visible: limitedMouse.containsMouse
                text: strings.t("notice.limited")
                fontFamily: root.fontFamily
              }
            }
          }

          // ---------- 2x2 Key Metrics Grid ----------
          Grid {
            visible: root.totals !== null
            width: parent.width
            columns: 2
            spacing: Style.space(8)
            readonly property real tileWidth: Math.floor((width - spacing) / 2)

            // Spend tile
            MetricTile {
              width: parent.tileWidth
              label: strings.t("metric.spend")
              value: root.totals ? root.formatUsd(root.totals.costUsd, false) : "\u2014"
              sublabel: root.spendDelta.text !== ""
                ? (root.spendDelta.text + " " + strings.t("metric.vsPrevious"))
                : ""
              subColor: root.spendDelta.direction === "down" ? root.accent : root.dim
            }

            // Saved tile
            MetricTile {
              width: parent.tileWidth
              label: strings.t("metric.saved")
              value: root.totals ? root.formatUsd(root.totals.savedUsd, false) : "\u2014"
              sublabel: (root.totals && (root.totals.costUsd + root.totals.savedUsd) > 0 && root.totals.savedUsd > 0)
                ? strings.t("metric.offList").arg(root.formatPct(root.totals.savedUsd / (root.totals.costUsd + root.totals.savedUsd), 0))
                : ""
              subColor: root.accent
            }

            // Requests tile
            MetricTile {
              width: parent.tileWidth
              label: strings.t("metric.requests")
              value: root.totals ? root.formatCount(root.totals.requests) : "\u2014"
              sublabel: {
                if (!root.totals || root.totals.requests <= 0) return ""
                var ok = strings.t("metric.successRate").arg(root.formatPct(root.totals.done / root.totals.requests, 1))
                if (root.totals.failed > 0) {
                  return ok + " · " + strings.tn("metric.failedCount", root.totals.failed).arg(root.formatCount(root.totals.failed))
                }
                return ok
              }
              subColor: (root.totals && root.totals.failed > 0) ? root.urgent : root.dim
            }

            // Tokens tile
            MetricTile {
              width: parent.tileWidth
              label: strings.t("metric.tokens")
              value: root.totals ? root.formatCount(root.totals.totalTokens) : "\u2014"
              sublabel: {
                if (!root.totals) return ""
                if (root.totals.cachedTokens > 0 && root.totals.promptTokens > 0) {
                  return strings.t("metric.cachedRate").arg(root.formatPct(root.totals.cachedTokens / root.totals.promptTokens, 0))
                }
                if (root.totals.totalTokens > 0) {
                  return strings.t("metric.tokenSplit")
                    .arg(root.formatCount(root.totals.promptTokens))
                    .arg(root.formatCount(root.totals.completionTokens))
                }
                return ""
              }
              subColor: root.dim
            }
          }

          // ---------- Sparkline Bar Chart ----------
          Column {
            visible: root.analytics !== null
            width: parent.width
            spacing: Style.space(6)

            Item {
              width: parent.width
              implicitHeight: Math.max(chartTitle.implicitHeight, chartToggle.implicitHeight)

              PanelSectionHeader {
                id: chartTitle
                text: root.chartMetric === "requests" ? strings.t("chart.titleRequests") : strings.t("chart.titleSpend")
                foreground: root.foreground
                fontFamily: root.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              ButtonGroup {
                id: chartToggle
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                focusable: false
                foreground: root.foreground
                accent: root.accent
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                value: root.chartMetric
                options: [
                  { value: "spend", label: strings.t("chart.toggleSpend") },
                  { value: "requests", label: strings.t("chart.toggleRequests") }
                ]
                onChanged: function(val) { root.chartMetric = val }
              }
            }

            BorderSurface {
              width: parent.width
              height: Style.space(76)
              radius: Style.cornerRadius
              color: root.subtleFill
              borderSpec: Border.controlSpec("normal", root.foreground, root.accent)

              PlainText {
                visible: root.seriesPoints.length === 0 || root.seriesPeakValue <= 0
                anchors.centerIn: parent
                text: strings.t("chart.empty")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              Row {
                id: chartBars
                visible: root.seriesPoints.length > 0 && root.seriesPeakValue > 0
                anchors.fill: parent
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(8)
                anchors.topMargin: Style.space(8)
                anchors.bottomMargin: Style.space(6)
                spacing: root.seriesPoints.length > 45 ? 1 : 2

                readonly property real slotWidth: root.seriesPoints.length > 0
                  ? Math.max(1, (width - spacing * (root.seriesPoints.length - 1)) / root.seriesPoints.length)
                  : 0

                Repeater {
                  model: root.seriesPoints

                  Item {
                    required property var modelData
                    required property int index
                    width: chartBars.slotWidth
                    height: chartBars.height

                    readonly property real rawValue: root.chartMetric === "requests" ? modelData.requests : modelData.costUsd
                    readonly property real ratio: root.seriesPeakValue > 0 ? Math.min(1, rawValue / root.seriesPeakValue) : 0
                    readonly property real barHeight: rawValue > 0 ? Math.max(3, Math.round(ratio * height)) : 2

                    Rectangle {
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.bottom: parent.bottom
                      height: parent.barHeight
                      radius: Math.min(2, width / 2)
                      color: barMouse.containsMouse
                        ? root.foreground
                        : (parent.rawValue > 0 ? root.accent : Util.alpha(root.foreground, 0.12))

                      Behavior on height {
                        NumberAnimation {
                          duration: Style.duration(180)
                          easing.type: Easing.Bezier
                          easing.bezierCurve: Style.easeOut
                        }
                      }
                    }

                    MouseArea {
                      id: barMouse
                      anchors.fill: parent
                      hoverEnabled: true
                    }

                    PanelToolTip {
                      visible: barMouse.containsMouse
                      text: root.formatSeriesTooltip(modelData)
                      fontFamily: root.fontFamily
                    }
                  }
                }
              }
            }
          }

          PanelSeparator {
            visible: root.analytics !== null
            foreground: root.foreground
          }

          // ---------- Detail Tabs ----------
          ButtonGroup {
            visible: root.analytics !== null
            focusable: false
            foreground: root.foreground
            accent: root.accent
            fontFamily: root.fontFamily
            fontSize: Style.font.caption
            value: root.activeTab
            options: [
              { value: "models", label: strings.t("tabs.models") },
              { value: "breakdown", label: strings.t("tabs.breakdown") },
              { value: "performance", label: strings.t("tabs.performance") }
            ]
            onChanged: function(val) { root.activeTab = val }
          }

          // ---------- Tab 1: Models ----------
          Column {
            visible: root.analytics !== null && root.activeTab === "models"
            width: parent.width
            spacing: Style.space(8)

            PlainText {
              visible: !root.analytics || root.analytics.byModel.length === 0
              text: strings.t("models.empty")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
            }

            Repeater {
              model: root.analytics ? root.analytics.byModel.slice(0, 8) : []

              BreakdownRow {
                required property var modelData
                width: parent.width
                title: modelData.shortName
                fullTitle: modelData.name
                amount: root.formatUsd(modelData.costUsd, false)
                subtitle: {
                  var base = strings.t("models.meta")
                    .arg(root.formatCount(modelData.requests))
                    .arg(root.formatCount(modelData.totalTokens))
                  if (modelData.savedUsd > 0) {
                    return base + " · " + strings.t("models.saved").arg(root.formatUsd(modelData.savedUsd, false))
                  }
                  return base
                }
                share: modelData.share
              }
            }
          }

          // ---------- Tab 2: Breakdown (Kind, Key, Media) ----------
          Column {
            visible: root.analytics !== null && root.activeTab === "breakdown"
            width: parent.width
            spacing: Style.space(10)

            PlainText {
              visible: root.analytics !== null
                && root.analytics.byKind.length === 0
                && root.analytics.byKey.length === 0
                && root.analytics.media.length === 0
              text: strings.t("breakdown.empty")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
            }

            Column {
              visible: root.analytics !== null && root.analytics.byKind.length > 0
              width: parent.width
              spacing: Style.space(6)

              PanelSectionHeader {
                text: strings.t("breakdown.byKind")
                foreground: root.foreground
                fontFamily: root.fontFamily
              }

              Repeater {
                model: root.analytics ? root.analytics.byKind.slice(0, 6) : []

                BreakdownRow {
                  required property var modelData
                  width: parent.width
                  title: modelData.name
                  fullTitle: modelData.name
                  amount: root.formatUsd(modelData.costUsd, false)
                  subtitle: strings.tn("breakdown.requests", modelData.requests).arg(root.formatCount(modelData.requests))
                  share: modelData.share
                }
              }
            }

            Column {
              visible: root.analytics !== null && root.analytics.byKey.length > 0
              width: parent.width
              spacing: Style.space(6)

              PanelSectionHeader {
                text: strings.t("breakdown.byKey")
                foreground: root.foreground
                fontFamily: root.fontFamily
              }

              Repeater {
                model: root.analytics ? root.analytics.byKey.slice(0, 6) : []

                BreakdownRow {
                  required property var modelData
                  width: parent.width
                  title: modelData.shortName
                  fullTitle: modelData.name
                  amount: root.formatUsd(modelData.costUsd, false)
                  subtitle: strings.tn("breakdown.requests", modelData.requests).arg(root.formatCount(modelData.requests))
                  share: modelData.share
                }
              }
            }

            Column {
              visible: root.analytics !== null && root.analytics.media.length > 0
              width: parent.width
              spacing: Style.space(6)

              PanelSectionHeader {
                text: strings.t("breakdown.media")
                foreground: root.foreground
                fontFamily: root.fontFamily
              }

              Repeater {
                model: root.analytics ? root.analytics.media.slice(0, 5) : []

                BreakdownRow {
                  required property var modelData
                  width: parent.width
                  title: Model.shortModelName(modelData.model)
                  fullTitle: modelData.model
                  amount: root.formatUsd(modelData.costUsd, false)
                  subtitle: strings.t("breakdown.mediaMeta")
                    .arg(root.formatCount(modelData.outputs || modelData.made))
                    .arg(modelData.size !== "" ? modelData.size : Model.formatLatencyMs(modelData.waitMs, Commons.I18n.formatNumber))
                  share: (root.totals && root.totals.costUsd > 0) ? Math.min(1, modelData.costUsd / root.totals.costUsd) : 0
                }
              }
            }
          }

          // ---------- Tab 3: Performance & Errors ----------
          Column {
            visible: root.analytics !== null && root.activeTab === "performance"
            width: parent.width
            spacing: Style.space(10)

            Column {
              width: parent.width
              spacing: Style.space(6)

              PanelSectionHeader {
                text: strings.t("perf.speed")
                foreground: root.foreground
                fontFamily: root.fontFamily
              }

              StatRow {
                width: parent.width
                label: strings.t("perf.ttft")
                value: root.totals
                  ? (Model.formatLatencyMs(root.totals.ttftP50Ms, Commons.I18n.formatNumber)
                     + " / "
                     + Model.formatLatencyMs(root.totals.ttftP95Ms, Commons.I18n.formatNumber))
                  : "\u2014"
              }

              StatRow {
                width: parent.width
                label: strings.t("perf.latency")
                value: root.totals
                  ? (Model.formatLatencyMs(root.totals.latencyP50Ms, Commons.I18n.formatNumber)
                     + " / "
                     + Model.formatLatencyMs(root.totals.latencyP95Ms, Commons.I18n.formatNumber))
                  : "\u2014"
              }

              StatRow {
                width: parent.width
                label: strings.t("perf.tps")
                value: root.totals ? Model.formatTps(root.totals.tpsP50, Commons.I18n.formatNumber) : "\u2014"
              }

              StatRow {
                width: parent.width
                label: strings.t("perf.streamed")
                value: (root.totals && root.totals.requests > 0)
                  ? root.formatPct(root.totals.streamed / root.totals.requests, 0)
                  : "\u2014"
              }

              StatRow {
                visible: root.analytics !== null && root.analytics.peak.requests > 0
                width: parent.width
                label: strings.t("perf.peak")
                value: root.analytics
                  ? strings.t("perf.peakValue").arg(root.formatCount(root.analytics.peak.requests))
                  : "\u2014"
              }
            }

            PanelSeparator {
              foreground: root.foreground
            }

            Column {
              width: parent.width
              spacing: Style.space(6)

              PanelSectionHeader {
                text: strings.t("perf.errors")
                foreground: root.foreground
                fontFamily: root.fontFamily
              }

              PlainText {
                visible: !root.analytics || root.analytics.errors.length === 0
                text: strings.t("perf.noErrors")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Repeater {
                model: root.analytics ? root.analytics.errors.slice(0, 6) : []

                BorderSurface {
                  required property var modelData
                  width: parent.width
                  implicitHeight: errItemCol.implicitHeight + Style.space(12)
                  radius: Style.cornerRadius
                  color: root.subtleFill
                  borderSpec: Border.flat(Util.alpha(root.urgent, 0.30), 1)

                  Column {
                    id: errItemCol
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: Style.space(6)
                    spacing: Style.space(2)

                    Item {
                      width: parent.width
                      implicitHeight: Math.max(errCodeTxt.implicitHeight, errCountTxt.implicitHeight)

                      PlainText {
                        id: errCodeTxt
                        text: (modelData.http > 0 ? (modelData.http + " ") : "") + modelData.code
                        color: root.urgent
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.bodySmall
                        font.bold: true
                        elide: Text.ElideRight
                        anchors.left: parent.left
                        anchors.right: errCountTxt.left
                        anchors.rightMargin: Style.space(6)
                      }

                      PlainText {
                        id: errCountTxt
                        text: strings.tn("perf.errorCount", modelData.count).arg(root.formatCount(modelData.count))
                          + (modelData.side === "you" ? (" · " + strings.t("perf.sideYou"))
                            : (modelData.side === "us" ? (" · " + strings.t("perf.sideUs")) : ""))
                        color: root.dim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        anchors.right: parent.right
                      }
                    }

                    PlainText {
                      visible: modelData.model !== "" || modelData.message !== ""
                      width: parent.width
                      text: modelData.model !== "" && modelData.message !== ""
                        ? (Model.shortModelName(modelData.model) + " — " + modelData.message)
                        : (modelData.message || Model.shortModelName(modelData.model))
                      color: root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      wrapMode: Text.WordWrap
                    }
                  }
                }
              }
            }
          }

          // ---------- Footer ----------
          PanelSeparator {
            foreground: root.foreground
          }

          Item {
            width: parent.width
            implicitHeight: Math.max(footerLeft.implicitHeight, footerRight.implicitHeight)

            PlainText {
              id: footerLeft
              text: root.autoRefreshEnabled
                ? strings.t("footer.auto").arg(Commons.I18n.formatNumber(root.refreshMinutes))
                : strings.t("footer.manual")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              anchors.left: parent.left
            }

            PlainText {
              id: footerRight
              text: strings.t("footer.hints")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              anchors.right: parent.right
            }
          }
        }
      }
    }
  }

  // ---- Reusable local components ----
  component MetricTile: BorderSurface {
    id: tileRoot
    property string label: ""
    property string value: "\u2014"
    property string sublabel: ""
    property color subColor: root.dim

    implicitHeight: tileCol.implicitHeight + Style.space(16)
    radius: Style.cornerRadius
    color: root.subtleFill
    borderSpec: Border.controlSpec("normal", root.foreground, root.accent)

    Column {
      id: tileCol
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: Style.space(8)
      spacing: Style.space(3)

      PlainText {
        text: tileRoot.label
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        width: parent.width
        elide: Text.ElideRight
      }

      PlainText {
        text: tileRoot.value
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.heading
        font.bold: true
        width: parent.width
        elide: Text.ElideRight
      }

      PlainText {
        visible: tileRoot.sublabel !== ""
        text: tileRoot.sublabel
        color: tileRoot.subColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        width: parent.width
        elide: Text.ElideRight
      }
    }
  }

  component BreakdownRow: Column {
    id: rowRoot
    property string title: ""
    property string fullTitle: ""
    property string amount: ""
    property string subtitle: ""
    property real share: 0

    spacing: Style.space(3)

    Item {
      width: parent.width
      implicitHeight: Math.max(titleTxt.implicitHeight, amountTxt.implicitHeight)

      PlainText {
        id: titleTxt
        text: rowRoot.title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
        elide: Text.ElideRight
        anchors.left: parent.left
        anchors.right: amountTxt.left
        anchors.rightMargin: Style.space(8)

        MouseArea {
          id: nameHover
          anchors.fill: parent
          hoverEnabled: rowRoot.fullTitle !== "" && rowRoot.fullTitle !== rowRoot.title
        }

        PanelToolTip {
          visible: nameHover.containsMouse
          text: Model.sanitizePlainText(rowRoot.fullTitle, Model.MAX_STRING_LEN)
          fontFamily: root.fontFamily
        }
      }

      PlainText {
        id: amountTxt
        text: rowRoot.amount
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
        anchors.right: parent.right
      }
    }

    Rectangle {
      width: parent.width
      height: Style.space(4)
      radius: height / 2
      color: Util.alpha(root.foreground, 0.10)

      Rectangle {
        width: Math.max(rowRoot.share > 0 ? 4 : 0, Math.round(parent.width * Math.max(0, Math.min(1, rowRoot.share))))
        height: parent.height
        radius: parent.radius
        color: root.accent

        Behavior on width {
          NumberAnimation {
            duration: Style.duration(180)
            easing.type: Easing.Bezier
            easing.bezierCurve: Style.easeOut
          }
        }
      }
    }

    PlainText {
      visible: rowRoot.subtitle !== ""
      width: parent.width
      text: rowRoot.subtitle
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      elide: Text.ElideRight
    }
  }

  component StatRow: Item {
    id: statRoot
    property string label: ""
    property string value: "\u2014"

    implicitHeight: Math.max(sLabel.implicitHeight, sVal.implicitHeight)

    PlainText {
      id: sLabel
      text: statRoot.label
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      anchors.left: parent.left
      anchors.right: sVal.left
      anchors.rightMargin: Style.space(8)
      elide: Text.ElideRight
    }

    PlainText {
      id: sVal
      text: statRoot.value
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      font.bold: true
      anchors.right: parent.right
    }
  }
}
