Pod::Spec.new do |s|
  s.name = 'TinkerPayments'
  s.version = '0.2.0'
  s.summary = 'Sell in-app purchases with StoreKit 2 and Tinker Payments.'
  s.homepage = 'https://github.com/Tinker-Digital-Ltd/tinker-payments-ios-sdk'
  s.license = { :type => 'MIT', :file => 'LICENSE' }
  s.author = 'Tinker'
  s.source = { :git => 'https://github.com/Tinker-Digital-Ltd/tinker-payments-ios-sdk.git', :tag => s.version.to_s }
  s.swift_version = '5.9'
  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '12.0'
  s.frameworks = 'StoreKit'
  s.source_files = 'Sources/TinkerPayments/**/*.swift'
  s.resource_bundles = { 'TinkerPaymentsPrivacy' => ['Sources/TinkerPayments/PrivacyInfo.xcprivacy'] }
end
