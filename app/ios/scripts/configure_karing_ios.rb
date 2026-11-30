require "xcodeproj"

ROOT = File.expand_path("../..", __dir__)
PROJECT_DIR = File.join(ROOT, "ios")
PROJECT_PATH = File.join(PROJECT_DIR, "Runner.xcodeproj")
BUNDLE_ID = ENV.fetch("BUNDLE_ID", "com.arman.karing")

unless BUNDLE_ID.match?(/\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z/)
  abort "Invalid BUNDLE_ID: #{BUNDLE_ID}"
end

app_group = ENV["APP_GROUP"].to_s.empty? ? "group.#{BUNDLE_ID}" : ENV["APP_GROUP"]
tunnel_id = ENV["TUNNEL_BUNDLE_ID"].to_s.empty? ? "#{BUNDLE_ID}.tunnel" : ENV["TUNNEL_BUNDLE_ID"]
info_path = File.join(PROJECT_DIR, "Runner", "Info.plist")
info = File.read(info_path)
info.gsub!("__APP_GROUP__", app_group)
info.gsub!("__TUNNEL_BUNDLE_ID__", tunnel_id)
File.write(info_path, info)

pubspec = File.read(File.join(ROOT, "pubspec.yaml"))
version = pubspec.match(/^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$/m) || abort("Invalid app version")

project = Xcodeproj::Project.open(PROJECT_PATH)
runner = project.targets.find { |target| target.name == "Runner" } || abort("Runner target not found")
runner_group = project.main_group.groups.find { |group| group.display_name == "Runner" }
runner_group ||= project.new_group("Runner", "Runner")

runner.build_configurations.each do |config|
  settings = config.build_settings
  settings["PRODUCT_BUNDLE_IDENTIFIER"] = BUNDLE_ID
  settings["IPHONEOS_DEPLOYMENT_TARGET"] = "15.0"
  settings["SDKROOT"] = "iphoneos"
  settings["TARGETED_DEVICE_FAMILY"] = "1"
  settings["CODE_SIGN_STYLE"] = "Automatic"
  settings["ENABLE_BITCODE"] = "NO"
  settings["MARKETING_VERSION"] = version[1]
  settings["CURRENT_PROJECT_VERSION"] = version[2]
  settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
  settings.delete("CODE_SIGN_ENTITLEMENTS")
  settings.delete("DEVELOPMENT_TEAM")
end

plugin = runner_group.new_file("KaringPlugin.swift")
scene = runner_group.new_file("SceneDelegate.swift")
[plugin, scene].each do |reference|
  unless runner.source_build_phase.files_references.include?(reference)
    runner.source_build_phase.add_file_reference(reference)
  end
end

project.save
