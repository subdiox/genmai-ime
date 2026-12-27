# Run with `brew ruby Tools/homebrew/test_cask.rb` after building Genmai.pkg.
# Inspect Homebrew's artifacts without installing or uninstalling anything.
require "cask/cask_loader"
require "digest"
require "open3"

build = Pathname(__dir__).join("../../build").expand_path
cask = Cask::CaskLoader.from_path(build/"homebrew/Casks/genmai.rb")
checksum = Digest::SHA256.file(build/"Genmai.pkg").hexdigest
raise "Incorrect package checksum" unless cask.sha256.to_s == checksum
raise "Homebrew must manage upgrades" if cask.auto_updates
raise "Missing model command" unless cask.caveats.lines.map(&:strip).include?("genmai model install")

raise "Missing logout instructions" unless cask.caveats.include?("Log out of macOS and log back in")
raise "Expected English caveats" unless cask.caveats.ascii_only?
raise "Missing build identifier" unless cask.url.to_s.match?(/Genmai\.pkg\?build=\d+$/)
notice = cask.artifacts.grep(Cask::Artifact::UninstallPostflightSteps).fetch(0).steps
raise "Unexpected uninstall operation" unless notice.size == 1 && notice.first["type"] == "warn" &&
                                             notice.first["message"].include?("log out of macOS")

# A saved preference for user-local input methods must not redirect the package or the CLI.
system_dir = Pathname("/Library/Input Methods")
helper = Pathname("Genmai.app/Contents/Resources/Genmai.app/Contents/MacOS/Genmai")
[{}, { input_methoddir: "~/Library/Input Methods" }].each do |preferences|
  cask.config = Cask::Config.new(explicit: preferences)
  artifacts = cask.artifacts
  packages = artifacts.grep(Cask::Artifact::Pkg)
  raise "Expected a system package" unless packages.map(&:summarize) == ["Genmai.pkg"] && packages.first.requires_sudo?
  raise "Unexpected installer script" if artifacts.grep(Cask::Artifact::Installer).any?

  uninstall = artifacts.grep(Cask::Artifact::Uninstall).fetch(0).directives
  raise "Unexpected uninstall script" if uninstall.key?(:script)
  raise "Missing receipt" unless Regexp.new(uninstall.fetch(:pkgutil)).match?("io.github.subdiox.genmai.pkg")
  raise "Unexpected per-user uninstall" if uninstall.key?(:trash) || uninstall.key?(:delete)

  command, wrapper = artifacts.grep(Cask::Artifact::CommandWrapper).fetch(0).to_args
  raise "Wrong CLI entry point" unless command == "genmai" && wrapper.fetch(:args) == ["--cli"]
  raise "Wrong CLI path" unless wrapper.fetch(:executable) == (system_dir/helper).to_s
end

%w[ja_JP.UTF-8 en_US.UTF-8].each do |locale|
  env = { "LANG" => locale, "LC_ALL" => locale }
  help, status = Open3.capture2e(env, (build/helper).to_s, "--cli", "--help")
  raise "Expected English CLI help" unless status.success? && help.include?("genmai model install") &&
                                           help.include?("Download the model") && help.ascii_only?
  error, status = Open3.capture2e(env, (build/helper).to_s, "--cli", "unknown")
  raise "Unexpected CLI usage error" unless status.exitstatus == 64 && error == help
end
puts "OK: system package, receipt, logout instructions and English command-line output"
