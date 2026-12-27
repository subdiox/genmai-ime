# Run with `brew ruby Tools/homebrew/test_cask.rb` after building Genmai.pkg.
# Inspect Homebrew's artifacts without installing or uninstalling anything.
require "cask/cask_loader"
require "digest"

build = Pathname(__dir__).join("../../build").expand_path
cask = Cask::CaskLoader.from_path(build/"homebrew/Casks/genmai.rb")
checksum = Digest::SHA256.file(build/"Genmai.pkg").hexdigest
raise "Incorrect package checksum" unless cask.sha256.to_s == checksum
raise "Homebrew must manage upgrades" if cask.auto_updates
raise "Missing model command" unless cask.caveats.lines.map(&:strip).include?("genmai model install")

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
  script = uninstall.fetch(:script)
  tool = "Genmai.app/Contents/Helpers/GenmaiInputSourceTool"
  raise "Missing input source helper" unless (build/tool).executable?
  raise "Wrong uninstall helper" unless script.fetch(:executable) == (system_dir/tool).to_s
  raise "Wrong uninstall action" unless script.fetch(:args) == ["--remove-system"] && script.fetch(:sudo)
  raise "Missing receipt" unless Regexp.new(uninstall.fetch(:pkgutil)).match?("io.github.subdiox.genmai.pkg")
  raise "Unexpected per-user uninstall" if uninstall.key?(:trash) || uninstall.key?(:delete)

  command, wrapper = artifacts.grep(Cask::Artifact::CommandWrapper).fetch(0).to_args
  raise "Wrong CLI entry point" unless command == "genmai" && wrapper.fetch(:args) == ["--cli"]
  raise "Wrong CLI path" unless wrapper.fetch(:executable) == (system_dir/helper).to_s
end

help = IO.popen([(build/helper).to_s, "--cli", "--help"], &:read)
raise "Missing model command in helper" unless help.include?("genmai model install")
puts "OK: system-wide Genmai.pkg, package receipt, CLI and model download instructions"
