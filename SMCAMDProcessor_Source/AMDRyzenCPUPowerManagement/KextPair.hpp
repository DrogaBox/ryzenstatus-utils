//
//  KextPair.hpp
//  AMDRyzenCPUPowerManagement
//
//  SMCAMDProcessor reads the driver's members where its own build has them, so
//  the two only fit when they are the same version. Kept apart from IOKit so
//  that tests/ can run it.
//
//  OSBundleCompatibleVersion covers one half. The kernel compares the version
//  a kext asks for with the version it finds, so a new plugin is refused beside
//  an old driver. It never compares the asked version with the driver's
//  compatible version, and an old plugin beside a new driver would load. So
//  the driver, which is the provider the plugin matches on, does not match a
//  plugin of another version. The kernel asks it before it loads the plugin.
//

#ifndef KextPair_hpp
#define KextPair_hpp

struct KextPair {
    static constexpr const char *kPLUGIN_CLASS = "SMCAMDProcessor";
    /// In the plugin's personality, from 3.50.0 on: the driver it was built with.
    /// In the driver's own, from 3.52.1 on: its version.
    static constexpr const char *kDRIVER_VERSION_KEY = "AMDRyzenDriverVersion";

    /// All three come from the two personalities, nullptr when one has none. Anything that is not our plugin is none of this rule's business.
    static bool mayAttach(const char *className, const char *builtWith, const char *driverVersion) {
        if (!className || !same(className, kPLUGIN_CLASS)) return true;
        return builtWith && driverVersion && same(builtWith, driverVersion);
    }

private:
    static bool same(const char *a, const char *b) {
        while (*a && *a == *b) { a++; b++; }
        return *a == *b;
    }
};

#endif /* KextPair_hpp */
