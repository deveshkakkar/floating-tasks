require 'xcodeproj'
project = Xcodeproj::Project.new('VoiceTrial.xcodeproj')
target = project.new_target(:application, 'VoiceTrial', :ios, '17.0')
target.add_file_references([project.main_group.new_file('main.m')])
%w[english.tzf silero.onnx 1.pcm 2.pcm 3.pcm 4.pcm].each do |name|
  target.resources_build_phase.add_file_reference(project.main_group.new_file(name))
end
target.build_configurations.each do |config|
  config.build_settings.merge!({
    'PRODUCT_BUNDLE_IDENTIFIER'=>'com.floatingbrain.asrtrial',
    'INFOPLIST_KEY_NSMicrophoneUsageDescription'=>'Record a short voice note for local TinyASR transcription on this iPhone.',
    'GENERATE_INFOPLIST_FILE'=>'YES', 'INFOPLIST_KEY_UILaunchScreen_Generation'=>'YES',
    'MARKETING_VERSION'=>'1.0', 'CURRENT_PROJECT_VERSION'=>'1',
    'CODE_SIGN_STYLE'=>'Automatic', 'CLANG_ENABLE_OBJC_ARC'=>'YES',
    'TARGETED_DEVICE_FAMILY'=>'1', 'OTHER_LDFLAGS'=>'$(SRCROOT)/src/target/aarch64-apple-ios/release/libtinyasr.a'
  })
end
project.save
