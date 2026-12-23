Pod::Spec.new do |s|
  s.name             = 'modesty'
  s.version          = '0.6.0'
  s.summary          = 'Video player that shows a frame only after the on-device model approved it.'
  s.homepage         = 'https://github.com/sobir-git/modesty'
  s.license          = { :type => 'Apache-2.0', :file => '../LICENSE' }
  s.author           = 'Sobir Bobiev'
  s.source           = { :path => '.' }
  s.source_files     = 'modesty/Sources/modesty/**/*.swift'
  s.dependency 'Flutter'
  s.platform         = :ios, '13.0'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
