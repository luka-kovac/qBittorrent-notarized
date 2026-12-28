# frozen_string_literal: true

require "digest"
require_relative "prepare_upstream"

module SerialBuild
  # Exclusions apply before includes. Includes only match original matrix
  # values and may replace fields introduced by an earlier include.
  def self.expand(matrix)
    axes = matrix.reject { |key, _| %w[include exclude].include?(key) }
    rows = axes.reduce([{}]) do |partial, (key, values)|
      raise "Expected a literal list for #{key}" unless values.is_a?(Array)
      partial.flat_map { |row| values.map { |value| row.merge(key => value) } }
    end
    matrix.fetch("exclude", []).each do |filter|
      rows.reject! { |row| filter.all? { |key, value| row.fetch(key) == value } }
    end
    original = rows
    rows = original.map(&:dup)
    matrix.fetch("include", []).each do |extra|
      matches = original.each_index.select do |i|
        extra.all? { |key, value| !axes.key?(key) || original[i][key] == value }
      end
      matches.each { |i| rows[i].merge!(extra) }
      rows << extra.dup if matches.empty?
    end
    raise "Empty upstream matrix" if rows.empty?
    raise "Dynamic matrix expressions need explicit support" if JSON.generate(rows).include?("${{")
    rows
  end

  def self.plan(rows, tag, source)
    names = rows.map do |row|
      gui = row.fetch("qbt_gui")
      lt = row.fetch("libtorrent").fetch("version")
      qt = row.fetch("qt_version")
      raise "Unsupported GUI choice" unless %w[GUI=ON GUI=OFF].include?(gui)
      raise "Unsupported dependency version" unless [lt, qt].all? { |v| v.match?(/\A\d+\.\d+\.\d+\z/) }
      "qBittorrent-CI_macOS_#{gui}_libtorrent-#{lt}_Qt-#{qt}"
    end
    rows.each_with_index.map do |row, index|
      digest = Digest::SHA256.hexdigest(JSON.generate([tag, source, row]))
      directory = names[index]
      directory += "__#{digest[0, 10]}" if names.count(directory) > 1
      { "artifact" => "qbt-#{digest}", "directory" => directory,
        "dmg" => row.fetch("qbt_gui") == "GUI=ON" ? "qbittorrent.dmg" : "qbittorrent-nox.dmg" }
    end.tap do |entries|
      raise "Duplicate build variants" unless entries.map { |e| e["artifact"] }.uniq.length == rows.length
    end
  end

  RESET = <<~'BASH'
    set -euo pipefail
    # Only in the disposable checkout on a hosted runner. Keep the generated
    # actions and the Qt/ccache installations outside the cleaned directories.
    test "${GITHUB_ACTIONS:-}" = true
    test "$PWD" = "$GITHUB_WORKSPACE"
    git restore --source=HEAD --worktree -- .
    git clean -ffdx -e /.notarized-release/
    rm -rf -- "$RUNNER_TEMP/openssl-arm64" "$RUNNER_TEMP/openssl-x86_64" \
      "$RUNNER_TEMP/openssl-x86_64-install" "$GITHUB_WORKSPACE/../openssl"
    rm -rf -- "$GITHUB_WORKSPACE/../boost" "$GITHUB_WORKSPACE/../libtorrent" \
      "$RUNNER_TEMP/qbt-prefix" "$RUNNER_TEMP/qbt-notarized"
    echo "QBT_PREFIX=$RUNNER_TEMP/qbt-prefix" >> "$GITHUB_ENV"
    echo "CMAKE_INSTALL_PREFIX=$RUNNER_TEMP/qbt-prefix" >> "$GITHUB_ENV"
  BASH

  def self.adapt_variant(action)
    action["inputs"]["artifact"] = { "description" => "Checkpoint name", "required" => true }
    steps = action.fetch("runs").fetch("steps")
    uploads = steps.select { |s| s.fetch("uses", "").start_with?("actions/upload-artifact@") }
    raise "Expected one final upstream artifact upload" unless uploads == [steps.last]
    upload = uploads.first
    unless upload.dig("with", "path") == "upload" && !upload.key?("if") && !upload["continue-on-error"]
      raise "Unexpected upload layout"
    end
    upload.fetch("with").merge!("name" => "${{ inputs.artifact }}", "if-no-files-found" => "error")

    steps.unshift("name" => "Clean previous build and dependency trees", "shell" => "bash", "run" => RESET)
    # Use the same upstream compile flags, but keep libtorrent out of /usr/local.
    steps.each do |step|
      next unless step["run"]&.include?("sudo cmake --install build")
      step["run"] = step["run"].sub(/^[ \t]*sudo cmake --install build[ \t]*$/) do
        <<~'BASH'
          cmake --install build --prefix "$QBT_PREFIX"
          echo "CMAKE_PREFIX_PATH=$QBT_PREFIX${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}" >> "$GITHUB_ENV"
        BASH
      end
      raise "Cannot isolate upstream CMake install" if step["run"].include?("sudo cmake --install build")
    end

    # Reuse identical Qt and ccache setups on the same host. Preserve the
    # upstream action references, parameters and ordering. A resumed build
    # always runs setup on its first non-skipped variant.
    steps.replace(steps.flat_map do |step|
      uses = step.fetch("uses", "")
      next [step] if step.key?("if") || step.key?("id")
      key = case uses
            when %r{\AChocobo1/setup-ccache-action@} then "QBT_CCACHE"
            when %r{\Ajurplel/install-qt-action@} then "QBT_QT"
            else next [step]
            end
      # Do not assume future matrix-dependent setup options are constant.
      refs = JSON.generate(step).scan(/fromJSON\(inputs\.matrix\)\.([\w.]+)/).flatten
      next [step] unless (refs - ["qt_version"]).empty?
      step["if"] = "${{ env.#{key} != fromJSON(inputs.matrix).qt_version }}"
      [step, { "name" => "Remember #{key} setup", "shell" => "bash",
               "run" => "echo '#{key}=${{ fromJSON(inputs.matrix).qt_version }}' >> \"$GITHUB_ENV\"" }]
    end)
    steps.insert(-2, {
      "name" => "Require signed package before checkpoint", "shell" => "bash",
      "run" => %q(test -f "$RUNNER_TEMP/qbt-notarized" && test -s "upload/${{ fromJSON(inputs.matrix).qbt_gui == 'GUI=ON' && 'qbittorrent' || 'qbittorrent-nox' }}.dmg")
    })
    action
  end

  # GitHub can evaluate nested action inputs again during post-job cleanup,
  # when inputs.matrix is empty. Freeze those values in each generated action.
  # Preserve other contexts (e.g. github, runner and env) for the runner.
  def self.bind_matrix(value, row)
    case value
    when Hash
      value.transform_values { |item| bind_matrix(item, row) }
    when Array
      value.map { |item| bind_matrix(item, row) }
    when String
      plain = value.match(/\A\$\{\{\s*fromJSON\(inputs\.matrix\)((?:\.\w+)+)\s*\}\}\z/)
      if plain
        field = row.dig(*plain[1].split(".").drop(1))
        return field if field.is_a?(String)
      end
      # qt_version is validated as a numeric dotted version by plan().
      value = value.gsub(/fromJSON\(inputs\.matrix\)\.qt_version\b/, "'#{row.fetch('qt_version')}'")
      value.gsub("fromJSON(inputs.matrix)") { "fromJSON('#{JSON.generate(row).gsub("'", "''")}')" }
    else
      value
    end
  end

  def self.write_actions(dir, wrapper, template)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "action.yml"), YAML.dump(wrapper))
    wrapper.dig("runs", "steps").each_with_index do |call, index|
      row = JSON.parse(call.fetch("with").fetch("matrix"))
      variant = Marshal.load(Marshal.dump(template))
      variant.dig("runs", "steps").map! do |step|
        step.key?("uses") ? bind_matrix(step, row) : step
      end
      target = File.join(dir, "variant-#{index}")
      FileUtils.mkdir_p(target)
      File.write(File.join(target, "action.yml"), YAML.dump(variant))
    end
  end

  def self.generate(workflow, tag, source)
    action, settings = UpstreamBuild.prepare(workflow)
    rows = expand(settings.fetch("matrix"))
    # Avoid repeatedly switching Qt installations when upstream tests several.
    rows = rows.group_by { |row| row.fetch("qt_version") }.values.flatten(1)
    entries = plan(rows, tag, source)
    variant = adapt_variant(action)
    inputs = variant["inputs"].reject { |key, _| %w[matrix artifact].include?(key) }
    pass = inputs.keys.to_h { |key| [key, "${{ inputs.#{key} }}"] }
    inputs["completed"] = { "description" => "Existing checkpoint names", "default" => "[]" }
    steps = rows.zip(entries).each_with_index.map do |(row, entry), index|
      {
        "name" => "Build #{entry.fetch('directory')}",
        "if" => "${{ !contains(fromJSON(inputs.completed), '#{entry.fetch('artifact')}') }}",
        "uses" => "./.notarized-release/upstream-build/variant-#{index}",
        "with" => pass.merge("matrix" => JSON.generate(row), "artifact" => entry.fetch("artifact"))
      }
    end
    wrapper = { "name" => "Build upstream variants in sequence", "description" => "One hosted Mac",
                "inputs" => inputs, "runs" => { "using" => "composite", "steps" => steps } }
    [wrapper, variant, entries, settings.fetch("runner")]
  end
end

if $PROGRAM_NAME == __FILE__
  file, dir = ARGV
  workflow = YAML.safe_load(File.read(file), aliases: false)
  wrapper, variant, entries, runner = SerialBuild.generate(workflow, ENV.fetch("UPSTREAM_TAG"), ENV.fetch("SOURCE_SHA"))
  SerialBuild.write_actions(dir, wrapper, variant)
  File.open(ENV.fetch("GITHUB_OUTPUT"), "a") do |out|
    out.puts "runner=#{JSON.generate(runner)}"
    out.puts "plan=#{JSON.generate(entries)}"
  end
  puts "One #{runner} runner, #{entries.length} upstream builds:"
  entries.each { |entry| puts entry["directory"] }
end
