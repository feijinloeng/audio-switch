import SwiftUI

/// The compact panorama configuration surface shown directly below an app's
/// output picker. It keeps the playback action and the controls that affect it
/// in one visible, short-lived menu-bar context.
struct PanoramaInlineControlsView: View {
    let audioEngine: TopologyPAudioEngine
    let app: AudioApp
    let onPlaybackChanged: () -> Void

    @State private var configuration: PanoramaGroupConfiguration
    @State private var endpointVolumes: [PanoramaEndpointID: Double] = [:]
    @State private var endpointMutes: [PanoramaEndpointID: Bool] = [:]
    @State private var isStartingPlayback = false
    @State private var startTask: Task<Void, Never>?
    @State private var playbackMessage: String?
    @State private var selectionMessage: String?
    @State private var showsStopConfirmation = false

    init(
        audioEngine: TopologyPAudioEngine,
        app: AudioApp,
        onPlaybackChanged: @escaping () -> Void = {}
    ) {
        self.audioEngine = audioEngine
        self.app = app
        self.onPlaybackChanged = onPlaybackChanged
        _configuration = State(initialValue: audioEngine.panoramaGroupConfiguration)
    }

    private var selectedIDs: Set<PanoramaEndpointID> {
        Set(configuration.members.map(\.endpointID))
    }

    private var selectedCandidates: [PanoramaEndpointCandidate] {
        let candidatesByID = Dictionary(
            audioEngine.panoramaEndpointCandidates.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return configuration.members.compactMap { candidatesByID[$0.endpointID] }
    }

    private var offlineMembers: [PanoramaGroupMember] {
        let connectedIDs = Set(audioEngine.panoramaEndpointCandidates.map(\.id))
        return configuration.members.filter { !connectedIDs.contains($0.endpointID) }
    }

    /// Require every saved member to remain connected and within the supported
    /// group bounds so offline members cannot silently bypass count checks.
    private var canStartPanoramaPlayback: Bool {
        !isStartingPlayback
            && offlineMembers.isEmpty
            && (2 ... PanoramaTopologyLimits.maximumMemberCount)
                .contains(selectedCandidates.count)
    }

    private var isPlaybackActive: Bool {
        audioEngine.isPanoramaGroupActive(for: app)
    }

    var body: some View {
        let outputStateRevision = audioEngine.outputStateRevision
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            if audioEngine.isPanoramaGroupConfigurationReadOnly {
                Label(
                    "全景组配置来自较新版本或无法安全读取，当前只读，原文件不会被覆盖。",
                    systemImage: "lock.fill"
                )
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            endpointPicker

            if let selectionMessage {
                Text(selectionMessage)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.orange)
            }

            if configuration.members.count < 2 {
                Text("至少选择两个设备后即可开始。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            CollapsibleSection(
                isExpanded: !selectedCandidates.isEmpty,
                animation: DesignTokens.Animation.drawer.animation
            ) {
                if !selectedCandidates.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Divider()
                        VStack(spacing: 0) {
                            ForEach(Array(selectedCandidates.enumerated()), id: \.element.id) { index, candidate in
                                memberControls(for: candidate)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                                if index < selectedCandidates.count - 1 {
                                    Divider()
                                        .padding(.vertical, DesignTokens.Spacing.sm)
                                }
                            }
                        }
                    }
                }
            }

            if let playbackMessage {
                Text(playbackMessage)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, DesignTokens.Spacing.sm)
        .onAppear { refreshEndpointVolumes() }
        .onDisappear {
            startTask?.cancel()
            startTask = nil
            isStartingPlayback = false
        }
        .onChange(of: selectedIDs) { _, _ in refreshEndpointVolumes() }
        .onChange(of: outputStateRevision) { _, _ in refreshEndpointVolumes() }
        .onChange(of: audioEngine.isPanoramaGroupActive(for: app)) { _, _ in
            refreshEndpointVolumes()
        }
        .onChange(of: audioEngine.panoramaGroupConfiguration) { _, updatedConfiguration in
            guard updatedConfiguration != configuration else { return }
            configuration = updatedConfiguration
        }
        // 选中变化、开始/关闭按钮切换时，让详情行与按钮平滑过渡
        .animation(DesignTokens.Animation.state.animation, value: configuration)
        .animation(DesignTokens.Animation.state.animation, value: isPlaybackActive)
        .alert("关闭全景播放？", isPresented: $showsStopConfirmation) {
            Button("取消", role: .cancel) {}
            Button("关闭", role: .destructive) {
                stopPanoramaPlayback()
            }
        } message: {
            Text("关闭后将停止全景播放，并恢复到之前的输出设备。")
        }
    }

    @ViewBuilder
    private var startButton: some View {
        if isPlaybackActive {
            Button("关闭") {
                showsStopConfirmation = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.red)
            .transition(.scale.combined(with: .opacity))
            .help("停止全景播放")
        } else {
            Button(isStartingPlayback ? "正在启动…" : "开始") {
                startTask?.cancel()
                startTask = Task { await startPanoramaPlayback() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canStartPanoramaPlayback)
            .transition(.scale.combined(with: .opacity))
        }
    }

    private var endpointPicker: some View {
        Group {
            if audioEngine.panoramaEndpointCandidates.isEmpty && offlineMembers.isEmpty {
                Text("未发现可用的输出设备")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            } else {
                endpointPickerContent
            }
        }
    }

    /// 复用一级菜单同一套组件：ScrollView + device 图标，与 DevicePickerBar 顶部那排完全同款，只是在全景里再显示一次。
    private var endpointPickerContent: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            // 与一级菜单共用同一视觉：横向滚动、可放多个设备，自适应宽度，8pt 起
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    ForEach(audioEngine.panoramaEndpointCandidates) { candidate in
                        endpointButton(candidate)
                    }
                    ForEach(offlineMembers, id: \.endpointID) { member in
                        offlineMemberButton(member)
                    }
                }
                .padding(.horizontal, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            startButton
        }
    }

    private func offlineMemberButton(_ member: PanoramaGroupMember) -> some View {
        let label = offlineDisplayLabel(for: member.endpointID)
        return Button {
            var members = configuration.members
            members.removeAll { $0.endpointID == member.endpointID }
            save(members)
            selectionMessage = nil
        } label: {
            SharedDeviceChip(
                symbolName: "speaker.slash",
                label: "\(label)(离线)",
                isSelected: true
            )
        }
        .buttonStyle(.pressable)
        .disabled(audioEngine.isPanoramaGroupConfigurationReadOnly)
        .help("该已保存设备当前离线，点击移除")
        .accessibilityLabel("\(label)，离线")
        .accessibilityValue("已选中，点击移除")
        .accessibilityAddTraits(.isSelected)
    }

    private func endpointButton(_ candidate: PanoramaEndpointCandidate) -> some View {
        let isSelected = selectedIDs.contains(candidate.id)
        return Button {
            if let reason = selectionDisabledReason(for: candidate) {
                selectionMessage = selectionMessageText(for: reason)
                return
            }
            toggleSelection(candidate)
            selectionMessage = nil
        } label: {
            SharedDeviceChip(
                symbolName: DevicePickerPresentation.iconName(for: candidate),
                label: displayLabel(for: candidate),
                isSelected: isSelected
            )
        }
        .buttonStyle(.pressable)
        .disabled(
            audioEngine.isPanoramaGroupConfigurationReadOnly
                || isSelectionDisabled(candidate)
        )
        .animation(DevicePickerMotionPolicy.selection.animation, value: isSelected)
        .help(unavailableReason(for: candidate) ?? candidate.name)
        .accessibilityLabel(candidate.name)
        .accessibilityValue(isSelected ? "已选中" : "未选中")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func memberControls(
        for candidate: PanoramaEndpointCandidate
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            // 详情标题也复用同一套小方块，保证三兄弟与设备列表同一视觉
            HStack {
                SharedDeviceChip(
                    symbolName: DevicePickerPresentation.iconName(for: candidate),
                    label: displayLabel(for: candidate),
                    isSelected: false
                )
                Spacer()
            }
            .help(candidate.name)

            endpointVolumeControl(for: candidate)
            panoramaSlider(
                title: "延迟",
                value: manualDelayBinding(for: candidate),
                valueText: "\(configuration.member(for: candidate.id)?.manualDelayMilliseconds ?? 0) ms",
                onEditingChanged: { editing in
                    if !editing { persistManualDelay() }
                }
            )
            .disabled(audioEngine.isPanoramaGroupConfigurationReadOnly)
        }
    }

    private func panoramaSlider(
        title: String,
        value: Binding<Double>,
        valueText: String,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.xs) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            VolumeSlider(
                value: value,
                isMuted: false,
                accessibilityLabel: title,
                accessibilityValue: { _ in valueText },
                onEditingChanged: onEditingChanged
            )
            .frame(width: DesignTokens.Dimensions.panoramaDetailSliderWidth)
            Text(valueText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                // 右边缘与音量行的静音喇叭图标对齐（54pt 数值列 + 间距 + 静音按钮宽度）
                .frame(width: 54 + DesignTokens.Spacing.xs + DesignTokens.Dimensions.muteButtonWidth, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func endpointVolumeControl(
        for candidate: PanoramaEndpointCandidate
    ) -> some View {
        let isMuted = endpointMuted(for: candidate)
        let clampedVolume = VolumeSlider.clampedFiniteUnit(endpointVolume(for: candidate))
        let valueText = isMuted ? "--" : "\(Int(clampedVolume * 100))%"

        return HStack(alignment: .center, spacing: DesignTokens.Spacing.xs) {
            Text("音量")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            VolumeSlider(
                value: endpointVolumeBinding(for: candidate),
                isMuted: isMuted,
                accessibilityLabel: "\(candidate.name) 音量",
                accessibilityValue: { _ in valueText }
            )
            .frame(width: DesignTokens.Dimensions.panoramaDetailSliderWidth)
            .help("调整此设备的系统输出音量")
            Text(valueText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 54, alignment: .trailing)
            MuteButton(isMuted: isMuted) {
                _ = audioEngine.setPanoramaEndpointMute(candidate.id, to: !isMuted)
                refreshEndpointVolumes()
            }
            .frame(width: DesignTokens.Dimensions.muteButtonWidth)
            .help("切换此设备的系统静音")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleSelection(_ candidate: PanoramaEndpointCandidate) {
        var members = configuration.members
        if selectedIDs.contains(candidate.id) {
            members.removeAll { $0.endpointID == candidate.id }
        } else {
            members.append(PanoramaGroupMember(endpointID: candidate.id))
        }
        save(members)
    }

    private func endpointVolume(for candidate: PanoramaEndpointCandidate) -> Double {
        VolumeSlider.clampedFiniteUnit(
            endpointVolumes[candidate.id]
                ?? Double(audioEngine.getPanoramaEndpointVolume(candidate.id))
        )
    }

    private func endpointMuted(for candidate: PanoramaEndpointCandidate) -> Bool {
        endpointMutes[candidate.id]
            ?? audioEngine.getPanoramaEndpointMute(candidate.id)
    }

    private func endpointVolumeBinding(for candidate: PanoramaEndpointCandidate) -> Binding<Double> {
        Binding(
            get: { endpointVolume(for: candidate) },
            set: { volume in
                let clampedVolume = VolumeSlider.clampedFiniteUnit(volume)
                _ = audioEngine.setPanoramaEndpointVolume(candidate.id, to: Float(clampedVolume))
                endpointVolumes[candidate.id] = VolumeSlider.clampedFiniteUnit(
                    Double(audioEngine.getPanoramaEndpointVolume(candidate.id))
                )
                endpointMutes[candidate.id] = audioEngine.getPanoramaEndpointMute(candidate.id)
            }
        )
    }

    private func refreshEndpointVolumes() {
        for candidate in selectedCandidates {
            endpointVolumes[candidate.id] = VolumeSlider.clampedFiniteUnit(
                Double(audioEngine.getPanoramaEndpointVolume(candidate.id))
            )
            endpointMutes[candidate.id] = audioEngine.getPanoramaEndpointMute(candidate.id)
        }
    }

    private func manualDelayBinding(for candidate: PanoramaEndpointCandidate) -> Binding<Double> {
        Binding(
            get: {
                Double(configuration.member(for: candidate.id)?.manualDelayMilliseconds ?? 0)
                    / Double(PanoramaGroupMember.maximumManualDelayMilliseconds)
            },
            set: { normalizedDelay in
                guard configuration.member(for: candidate.id) != nil,
                      normalizedDelay.isFinite else { return }
                let clamped = VolumeSlider.clampedFiniteUnit(normalizedDelay)
                let maximumDelay = Double(PanoramaGroupMember.maximumManualDelayMilliseconds)
                let milliseconds = Int((clamped * maximumDelay / 10).rounded()) * 10
                updateMember(candidate, manualDelayMilliseconds: milliseconds)
                audioEngine.previewPanoramaDelay(
                    endpointID: candidate.id,
                    milliseconds: milliseconds
                )
            }
        )
    }

    private func updateMember(
        _ candidate: PanoramaEndpointCandidate,
        manualDelayMilliseconds: Int
    ) {
        var members = configuration.members
        guard let index = members.firstIndex(where: { $0.endpointID == candidate.id }) else { return }
        members[index] = PanoramaGroupMember(
            endpointID: candidate.id,
            manualDelayMilliseconds: manualDelayMilliseconds
        )
        configuration = PanoramaGroupConfiguration(members: members)
    }

    private func persistManualDelay() {
        audioEngine.savePanoramaGroupConfiguration(configuration)
        playbackMessage = "延迟已保存。"
    }

    private func save(_ members: [PanoramaGroupMember]) {
        configuration = PanoramaGroupConfiguration(members: members)
        audioEngine.savePanoramaGroupConfiguration(configuration)
        playbackMessage = nil
    }

    private func startPanoramaPlayback() async {
        guard !isStartingPlayback else { return }
        playbackMessage = nil
        audioEngine.savePanoramaGroupConfiguration(configuration)
        isStartingPlayback = true
        defer {
            isStartingPlayback = false
            startTask = nil
        }
        let didStart = await startPanoramaRouteWithRetry()
        guard !Task.isCancelled else { return }
        if didStart {
            refreshEndpointVolumes()
            onPlaybackChanged()
        }
        playbackMessage = didStart
            ? "已为“\(app.name)”启动全景播放。"
            : "无法启动全景播放。请确认“\(app.name)”仍在播放，且所有已选设备保持连接。"
    }

    private func stopPanoramaPlayback() {
        startTask?.cancel()
        startTask = nil
        isStartingPlayback = false
        playbackMessage = "正在停止全景播放…"
        Task { @MainActor in
            let stopped = await audioEngine.stopPanoramaGroup(for: app)
            playbackMessage = stopped
                ? "已停止全景播放。"
                : "全景播放已关闭，但恢复原输出失败"
            refreshEndpointVolumes()
            onPlaybackChanged()
        }
    }

    private func startPanoramaRouteWithRetry() async -> Bool {
        for delay in [Duration.zero, .milliseconds(300), .milliseconds(700)] {
            guard !Task.isCancelled else { return false }
            if delay != .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return false
                }
            }
            guard !Task.isCancelled else { return false }
            if await audioEngine.routeAppToPanoramaGroup(app) { return true }
            if audioEngine.permission.status == .denied { return false }
        }
        return false
    }

    private func isSelectionDisabled(_ candidate: PanoramaEndpointCandidate) -> Bool {
        if selectedIDs.contains(candidate.id) { return false }
        if case .unavailable = candidate.availability { return true }
        return false
    }

    private func unavailableReason(for candidate: PanoramaEndpointCandidate) -> String? {
        if case let .unavailable(reason) = candidate.availability { return reason }
        return selectionDisabledReason(for: candidate)
    }

    private func selectionDisabledReason(for candidate: PanoramaEndpointCandidate) -> String? {
        let candidatesByID = Dictionary(
            audioEngine.panoramaEndpointCandidates.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let selected = configuration.members.map { member in
            candidatesByID[member.endpointID] ?? PanoramaEndpointCandidate(
                id: member.endpointID,
                name: offlineDisplayLabel(for: member.endpointID),
                transport: .wired,
                availability: .unavailable(reason: "设备当前离线")
            )
        }
        return PanoramaSelectionConstraint.disabledReason(for: candidate, selected: selected)
    }

    private func selectionMessageText(for reason: String) -> String {
        if reason == PanoramaSelectionConstraint.maximumMembersReason {
            return "最多选择四路，请先取消一个已选设备后再选择此设备。"
        }
        return reason
    }

    private func offlineDisplayLabel(for endpointID: PanoramaEndpointID) -> String {
        switch endpointID {
        case let .macDevice(uid):
            return audioEngine.settingsManager.deviceAlias(for: uid) ?? uid
        }
    }

    // 与一级完全同一套：直接复用一级的别名 + 命名逻辑（同一设备在两处显示必须一字不差）
    private func displayLabel(for candidate: PanoramaEndpointCandidate) -> String {
        if case let .macDevice(uid) = candidate.id {
            if let alias = audioEngine.settingsManager.deviceAlias(for: uid) {
                return alias
            }
            if let device = audioEngine.outputDevices.first(where: { $0.uid == uid }) {
                return DeviceDisplayName.label(for: device.name, transport: device.transport)
            }
        }
        return DeviceDisplayName.label(for: candidate)
    }
}
