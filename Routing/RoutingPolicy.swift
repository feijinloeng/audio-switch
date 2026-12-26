enum RoutingPolicy {
    static func effectiveDeviceUID(configuredUID: String?, systemDefaultUID: String) -> String {
        configuredUID ?? systemDefaultUID
    }
}
