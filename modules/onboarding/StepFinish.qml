pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import qs.modules.theme
import qs.modules.services
import qs.modules.globals
import qs.modules.components.kit
import qs.config
import "FinishModel.js" as Finish
import "TerminalChoice.js" as Choice

// Done: a summary of the setup (one card per area, live install progress),
// on Hyprland the "only shell" choice, links to Settings and the big
// "Start using" button. Installs keep running in the backend after the
// wizard closes.
Item {
    id: root

    property OnboardingState wizard

    readonly property var split: Finish.splitInstalls(wizard ? wizard.installs : [], ExtrasService.catalog)
    readonly property var apps: Finish.installSummary(root.split.apps, ExtrasService.status, ExtrasService.progress)
    readonly property var ai: Finish.installSummary(root.split.ai, ExtrasService.status, ExtrasService.progress)
    readonly property string voiceState: ExtrasService.cardState("voice")
    readonly property var voiceProgress: ExtrasService.progress["voice"] ?? null
    readonly property bool installing: ExtrasService.busy
    // compact: a small card (720p): no logo and the title role, so the
    // summary, the only-shell choice and the update channel fit; tight: up
    // to a 1080p card, the smaller logo and spacing for the same reason
    // (the content fits the Flickable unscrolled; it scrolls only when an
    // install note or the expanded only-shell details are added)
    readonly property bool compact: height < 560
    readonly property bool tight: height < 720

    // "2 installed · 1 failed · 1 installing"
    function installLine(s, none) {
        if (s.total === 0)
            return none;
        const parts = [];
        if (s.installed > 0)
            parts.push(I18n.tn("onboarding.finish.installed_n", s.installed));
        if (s.failed > 0)
            parts.push(I18n.tn("onboarding.finish.failed_n", s.failed));
        if (s.installing > 0)
            parts.push(I18n.tn("onboarding.finish.installing_n", s.installing));
        return parts.length > 0 ? parts.join(" · ") : none;
    }

    readonly property var cards: {
        const w = root.wizard;
        if (!w)
            return [];
        const term = String(w.get("general.terminal") || "");
        const preset = TerminalLookService.presets.find(p => p.id === Config.terminal.prompt);
        // never "prompt on" for a login shell that will not load it
        const login = Choice.loginState(TerminalLookService.status, w.choices.fishDefault === true, ExtrasService.cardState("fish"), Choice.loginJobs(ExtrasService.jobs));
        const outcome = Choice.promptOutcome(Config.terminal.enabled && !!preset, login, Choice.fishInTerminal(term, Config.terminal.shell, Config.apps && Config.apps.theming && Config.apps.theming.kitty, TerminalLookService.status));
        const prompt = outcome === "on" ? preset.name : (outcome === "pending" ? I18n.t("onboarding.finish.terminal.pending", preset.name) : (outcome === "failed" ? I18n.t("onboarding.finish.terminal.failed", preset.name) : (outcome === "fish_only" ? I18n.t("onboarding.finish.terminal.fish_only", preset.name) : "")));
        const aiNames = Finish.installedAi(ExtrasService.catalog, ExtrasService.status);
        return [
            {
                "id": "displays",
                "icon": "monitor",
                "label": I18n.t("onboarding.finish.displays"),
                "value": Finish.displaysLine(DisplaysService.currentConfigs()) || I18n.t("onboarding.finish.unchanged")
            },
            {
                "id": "keyboard",
                "icon": "keyboard",
                "label": I18n.t("onboarding.keyboard.title"),
                "value": Finish.layoutsLine(KeyboardService.effective.layouts) || "US"
            },
            {
                "id": "look",
                "icon": "palette",
                "label": I18n.t("onboarding.finish.preset"),
                "value": w.chosenPreset !== "" ? w.chosenPreset : I18n.t("onboarding.finish.look_current")
            },
            {
                "id": "terminal",
                "icon": "terminal",
                "label": I18n.t("onboarding.terminal.title"),
                "value": [term, prompt, Config.terminal.greeting === "fastfetch" ? I18n.t("onboarding.finish.terminal.fetch") : ""].filter(s => s !== "").join(" · ")
            },
            {
                "id": "apps",
                "icon": "squaresFour",
                "label": I18n.t("onboarding.apps.title"),
                "value": root.installLine(root.apps, I18n.t("onboarding.finish.apps_none")),
                "busy": root.apps.installing > 0,
                "percent": root.apps.percent,
                "muted": root.apps.total === 0
            },
            {
                "id": "ai",
                "icon": "sparkle",
                "label": I18n.t("onboarding.finish.ai"),
                "value": w.get("ai.enabled") === false ? I18n.t("onboarding.off") : (root.ai.installing > 0 ? root.installLine(root.ai, "") : (aiNames.length > 0 ? aiNames.join(", ") : I18n.t("onboarding.finish.ai_cloud"))),
                "busy": root.ai.installing > 0,
                "percent": root.ai.percent,
                "muted": w.get("ai.enabled") === false
            },
            {
                "id": "voice",
                "icon": "mic",
                "label": I18n.t("onboarding.finish.voice"),
                "value": root.voiceState === "installed" ? I18n.t("onboarding.finish.voice_ready") : (root.voiceState === "installing" ? I18n.t("onboarding.finish.voice_installing") : I18n.t("onboarding.finish.voice_off")),
                "busy": root.voiceState === "installing",
                "percent": root.voiceProgress && root.voiceProgress.state === "running" ? root.voiceProgress.percent : -1,
                "muted": root.voiceState !== "installed" && root.voiceState !== "installing"
            }
        ];
    }

    function openSettings(category) {
        if (category !== "")
            GlobalStates.settingsCategory = category;
        root.wizard.start();
        if (!GlobalStates.settingsWindowVisible)
            GlobalShortcuts.toggleSettings();
    }

    Component.onCompleted: {
        ExtrasService.load();
        TerminalLookService.load();
        if (ExclusiveService.supported)
            ExclusiveService.refresh();
    }

    readonly property int columns: width >= 840 ? 4 : (width >= 600 ? 3 : 2)

    Flickable {
        id: flick
        objectName: "finishFlick"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: actions.top
        anchors.bottomMargin: Space.l
        contentWidth: width
        contentHeight: Math.max(height, column.implicitHeight)
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: ScrollBar {
            // shown whenever there is more below, not only while scrolling
            policy: column.implicitHeight > flick.height ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff
        }

        Column {
            id: column
            width: Math.min(flick.width - Space.m, Space.px(1000))
            x: (flick.width - width) / 2
            y: Math.max(0, (flick.height - implicitHeight) / 2)
            topPadding: Space.xs
            spacing: root.tight ? Space.l : Space.xl

            // ---- hero --------------------------------------------------------
            Column {
                width: parent.width
                spacing: Space.s

                SakuraLogo {
                    visible: !root.compact
                    anchors.horizontalCenter: parent.horizontalCenter
                    size: root.tight ? Space.px(52) : Math.min(Space.controlXL, Math.round(root.height * 0.12))
                }
                KitText {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    role: root.compact ? "title" : "display"
                    font.weight: Font.DemiBold
                    text: I18n.t("onboarding.finish.title")
                }
                KitText {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.WordWrap
                    role: "secondary"
                    text: I18n.t("onboarding.finish.subtitle")
                }
            }

            // ---- summary -----------------------------------------------------
            Group {
                width: parent.width

                Grid {
                    id: grid
                    objectName: "summaryGrid"
                    width: parent.width
                    columns: root.columns
                    columnSpacing: Space.m
                    rowSpacing: Space.xs
                    readonly property real cell: Math.floor((width - (root.columns - 1) * columnSpacing) / root.columns)

                    Repeater {
                        model: root.cards
                        delegate: SummaryCard {
                            required property var modelData
                            objectName: "summary:" + modelData.id
                            width: grid.cell
                            icon: modelData.icon
                            label: modelData.label
                            value: modelData.value
                            busy: modelData.busy === true
                            percent: modelData.percent ?? -1
                            muted: modelData.muted === true
                        }
                    }
                }
            }

            // ---- installs still running -------------------------------------
            Row {
                objectName: "backgroundNote"
                visible: root.installing
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: Space.s
                Text {
                    anchors.verticalCenter: parent.verticalCenter
                    text: Icons.hourglass
                    font.family: Icons.font
                    font.pixelSize: Type.iconSize("secondary")
                    color: Type.secondary
                }
                KitText {
                    anchors.verticalCenter: parent.verticalCenter
                    role: "secondary"
                    text: I18n.t("onboarding.finish.background")
                }
            }

            // ---- Hyprland: the only shell -------------------------------------
            Loader {
                objectName: "exclusiveLoader"
                width: parent.width
                active: !!root.wizard && root.wizard.exclusiveOffered
                visible: active
                sourceComponent: ExclusiveChoice {
                    wizard: root.wizard
                    onExpanded: scrollEnd.restart()
                }
            }

            // ---- update channel (after the summary and the only-shell choice) -----
            UpdateChannelChoice {
                objectName: "updateChannel"
                width: parent.width
                wizard: root.wizard
            }

            KitText {
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.WordWrap
                role: "caption"
                text: I18n.t("onboarding.finish.again", Brand.appId + " onboarding")
            }
        }
    }

    NumberAnimation {
        id: scrollEnd
        target: flick
        property: "contentY"
        to: Math.max(0, flick.contentHeight - flick.height)
        duration: Motion.morph.duration
        easing.type: Motion.morph.easing
    }

    // ---- links + start: always in view ---------------------------------------
    Row {
        id: actions
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        spacing: Space.m

        FocusChip {
            objectName: "finishSpecials"
            anchors.verticalCenter: parent.verticalCenter
            icon: Icons.squaresFour
            text: I18n.t("onboarding.finish.specials")
            onClicked: root.openSettings("specials")
        }
        FocusChip {
            objectName: "finishStart"
            anchors.verticalCenter: parent.verticalCenter
            primary: true
            icon: Icons.checkCircle
            width: implicitWidth + Space.xl * 2
            height: Space.controlM
            text: I18n.t("onboarding.finish.start", Brand.displayName)
            onClicked: root.wizard.start()
        }
        FocusChip {
            objectName: "finishOpenSettings"
            anchors.verticalCenter: parent.verticalCenter
            icon: Icons.gear
            text: I18n.t("onboarding.finish.open_settings")
            onClicked: root.openSettings("")
        }
    }
}
