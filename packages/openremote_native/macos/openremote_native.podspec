# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint openremote_native.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'openremote_native'
  s.version          = '0.0.1'
  s.summary          = 'Native window materials (Liquid Glass, vibrancy, Mica) and the iOS 26 tab bar for OpenRemote.'
  s.description      = <<-DESC
Native window materials (Liquid Glass, vibrancy, Mica) and the iOS 26 tab bar for OpenRemote.
                       DESC
  s.homepage         = 'https://github.com/pepedd864/open-remote'
  s.license          = { :type => 'GPL-3.0-only', :file => '../LICENSE' }
  s.author           = 'pepedd864'

  s.source           = { :path => '.' }
  s.source_files = 'openremote_native/Sources/openremote_native/**/*', 'openremote_native/Sources/PairingIPC/**/*.{h,m}'

  # If your plugin requires a privacy manifest, for example if it collects user
  # data, update the PrivacyInfo.xcprivacy file to describe your plugin's
  # privacy impact, and then uncomment this line. For more information,
  # see https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
  # s.resource_bundles = {'openremote_native_privacy' => ['openremote_native/Sources/openremote_native/PrivacyInfo.xcprivacy']}

  s.dependency 'FlutterMacOS'

  s.platform = :osx, '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version = '5.9'
end
