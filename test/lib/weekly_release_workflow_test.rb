# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"

class WeeklyReleaseWorkflowTest < ActiveSupport::TestCase
  WORKFLOW = Rails.root.join(".github/workflows/docker.yml")
  REPOSITORY = "Pedro-Revez-Silva/shelfarr"
  IMAGE = "ghcr.io/pedro-revez-silva/shelfarr-v2"
  COMPANION_IMAGE = "ghcr.io/pedro-revez-silva/shelfarr-v2-libation"
  V1_IMAGES = %w[ghcr.io/pedro-revez-silva/shelfarr ghcr.io/pedro-revez-silva/shelfarr-libation].freeze
  SHELFARR_DIGEST = "sha256:#{'a' * 64}"
  COMPANION_DIGEST = "sha256:#{'b' * 64}"
  PUBLIC_REGISTRY = {
    "token-shelfarr-v2" => [ "200" ], "token-shelfarr-v2-libation" => [ "200" ],
    "manifest-shelfarr-v2" => [ "200" ], "manifest-shelfarr-v2-libation" => [ "200" ]
  }.freeze
  RELEASE_OUTPUTS = { "head_sha" => "c" * 40, "tag" => "v2-2026.12.09.1-beta", "prerelease" => "true" }.freeze

  setup do
    @workflow = YAML.safe_load(WORKFLOW.read, aliases: true)
    @directory = Dir.mktmpdir("weekly-release")
    @today = Time.now.utc.strftime("%Y.%m.%d")
  end

  teardown do
    FileUtils.remove_entry(@directory)
  end

  test "the workflow releases the branch and packages this source's release channel names" do
    channel = Shelfarr::ReleaseChannel.load(Rails.root)
    environment = @workflow.fetch("env").transform_values { |value| expand(value.to_s, {}) }

    assert_equal channel.branch, environment.fetch("RELEASE_BRANCH")
    assert_equal channel.image_name(REPOSITORY), "#{environment.fetch('REGISTRY')}/#{environment.fetch('IMAGE_NAME').downcase}"
    assert_equal channel.companion_image_name(REPOSITORY),
      "#{environment.fetch('REGISTRY')}/#{environment.fetch('LIBATION_COMPANION_IMAGE_NAME').downcase}"
    assert_equal [ IMAGE, COMPANION_IMAGE ], [ channel.image_name(REPOSITORY), channel.companion_image_name(REPOSITORY) ]
  end

  test "a beta source publishes beta-only tags of the separate packages and a prerelease that never becomes latest" do
    checkout = source_checkout(channel: "beta", existing_tags: [ "v2-#{@today}.1" ])

    outputs = plan(checkout)

    assert_equal "true", outputs.fetch("should_release")
    assert_equal [ "v2", IMAGE, COMPANION_IMAGE, "false" ],
      outputs.values_at("branch", "image_name", "companion_image_name", "make_latest")
    assert_equal "v2-#{@today}.2-beta", outputs.fetch("tag")
    assert_equal [ "#{IMAGE}:#{@today}.2-beta", "#{IMAGE}:beta" ], image_tags("meta", "IMAGE_NAME", outputs)
    assert_equal [ "#{COMPANION_IMAGE}:#{@today}.2-beta", "#{COMPANION_IMAGE}:beta" ],
      image_tags("libation_meta", "LIBATION_COMPANION_IMAGE_NAME", outputs)

    release = create_release(checkout, outputs)

    assert_equal [ "release", "create", "v2-#{@today}.2-beta", "--target", git(checkout, "rev-parse", "HEAD"),
      "--title", "Shelfarr 2.0 Beta (build #{@today}.2-beta)", "--notes-file", "release-body.txt",
      "--prerelease", "--latest=false" ], release.fetch(:arguments)
    assert release.fetch(:body).start_with?(<<~NOTES), release.fetch(:body)
      > [!WARNING]
      > **Early beta / test release of Shelfarr 2.0.** Shelfarr 2.0 is under active development: expect bugs, rough edges and breaking changes between builds.
      > Back up `/rails/storage` before upgrading.
      > If you want the stable release, stay on Shelfarr 1.x: the `main` branch and the `ghcr.io/pedro-revez-silva/shelfarr:latest` image.

    NOTES
    assert_includes release.fetch(:body), "- #{IMAGE}:beta\n"
    assert_includes release.fetch(:body), "- #{COMPANION_IMAGE}:beta\n"
    assert_no_match(/:latest$/, release.fetch(:body))
    V1_IMAGES.each { |image| assert_no_match(/^- #{Regexp.escape(image)}:/, release.fetch(:body)) }
  end

  test "a source promoted to stable moves latest on the separate packages without becoming GitHub's latest release" do
    checkout = source_checkout(channel: "stable", existing_tags: [ "v2-#{@today}.1-beta" ])

    outputs = plan(checkout)

    assert_equal "v2-#{@today}.2", outputs.fetch("tag")
    assert_equal "false", outputs.fetch("make_latest")
    assert_equal [ "#{IMAGE}:#{@today}.2", "#{IMAGE}:latest" ], image_tags("meta", "IMAGE_NAME", outputs)
    assert_equal [ "#{COMPANION_IMAGE}:#{@today}.2", "#{COMPANION_IMAGE}:latest" ],
      image_tags("libation_meta", "LIBATION_COMPANION_IMAGE_NAME", outputs)

    release = create_release(checkout, outputs)

    assert_equal [ "release", "create", "v2-#{@today}.2", "--target", git(checkout, "rev-parse", "HEAD"),
      "--title", "Shelfarr 2.0 (build #{@today}.2)", "--notes-file", "release-body.txt", "--latest=false" ],
      release.fetch(:arguments)
    assert_includes release.fetch(:body), "- #{IMAGE}:latest\n"
    assert_no_match(/WARNING|Early beta/, release.fetch(:body))
    V1_IMAGES.each { |image| assert_no_match(/^- #{Regexp.escape(image)}:/, release.fetch(:body)) }
  end

  test "Shelfarr 1.x tags neither number nor stand in for this line's releases" do
    checkout = source_checkout(channel: "beta", existing_tags: [ "v#{@today}.1", "v#{@today}.2", "v#{@today}.3-beta" ])

    outputs = plan(checkout)

    assert_equal "true", outputs.fetch("should_release")
    assert_equal "", outputs.fetch("previous_tag")
    assert_equal "v2-#{@today}.1-beta", outputs.fetch("tag")
  end

  test "the previous release is this line's newest tag even when a Shelfarr 1.x tag is newer" do
    checkout = source_checkout(channel: "beta", existing_tags: [])
    git(checkout, "tag", "v2-2026.01.06.1-beta", "HEAD~1")
    git(checkout, "tag", "v#{@today}.1")
    push_tags(checkout)

    outputs = plan(checkout)

    assert_equal "true", outputs.fetch("should_release")
    assert_equal "v2-2026.01.06.1-beta", outputs.fetch("previous_tag")
    assert_equal "v2-#{@today}.1-beta", outputs.fetch("tag")
  end

  test "a release plan that would become GitHub's latest release or name other packages publishes nothing" do
    [
      [ { "IMAGE_NAME" => REPOSITORY }, "image_name=" ],
      [ { "LIBATION_COMPANION_IMAGE_NAME" => "#{REPOSITORY}-libation" }, "companion_image_name=" ],
      [ { "RELEASE_BRANCH" => "main" }, "branch=main" ]
    ].each do |overrides, message|
      checkout = source_checkout(channel: "beta", existing_tags: [])

      output, status, written = run_plan_step(checkout, overrides)

      assert_not status.success?, output
      assert_includes output, message
      assert_equal "", written
    end

    checkout = source_checkout(channel: "stable", existing_tags: [])
    planner = File.join(checkout, "bin/release-plan")
    File.write(planner, File.read(planner).sub("print result.to_github_output",
      'print result.to_github_output.sub("make_latest=false", "make_latest=true")'))
    output, status, written = run_plan_step(checkout)
    assert_not status.success?, output
    assert_includes output, "must never become GitHub's latest release"
    assert_equal "", written
  end

  test "the publish step refuses a plan that would become GitHub's latest release" do
    checkout = source_checkout(channel: "stable", existing_tags: [])
    outputs = plan(checkout).merge("make_latest" => "true")

    output, status = run_publish_step(checkout, outputs)

    assert_not status.success?, output
    assert_includes output, "Refusing an inconsistent stable release plan"
  end

  test "an unknown or missing channel publishes nothing" do
    [ "channel: nightly\nseries: \"2.0\"\nbranch: v2\n", "channel: beta\nseries: \"2.0\"\nbranch: main\n", nil ].each do |source|
      checkout = source_checkout(channel: "beta", existing_tags: [])
      channel_file = File.join(checkout, "config/release_channel.yml")
      source ? File.write(channel_file, source) : File.delete(channel_file)
      commit(checkout, "change the channel")

      output, status, written = run_plan_step(checkout)

      assert_not status.success?, output
      assert_equal "", written
    end
  end

  test "an unchanged source since the last release is skipped" do
    checkout = source_checkout(channel: "beta", existing_tags: [])
    git(checkout, "tag", "v2-#{@today}.1-beta")
    push_tags(checkout)

    outputs = plan(checkout)

    assert_equal "false", outputs.fetch("should_release")
    assert_equal "v2-#{@today}.1-beta", outputs.fetch("previous_tag")
    assert_equal "", outputs.fetch("tag")
  end

  test "both candidates must be anonymously pullable before either is promoted" do
    output, status, log = run_visibility_gate(PUBLIC_REGISTRY)

    assert status.success?, output
    assert_includes output, "#{IMAGE}@#{SHELFARR_DIGEST} is anonymously pullable"
    assert_includes output, "#{COMPANION_IMAGE}@#{COMPANION_DIGEST} is anonymously pullable"
    assert_equal [ "token-shelfarr-v2", "manifest-shelfarr-v2", "token-shelfarr-v2-libation", "manifest-shelfarr-v2-libation" ],
      log.lines.map { |line| line.split.first }
    assert_includes log, "https://ghcr.io/token?service=registry.ghcr.io&scope=repository:pedro-revez-silva/shelfarr-v2:pull"
    assert_includes log, "https://ghcr.io/v2/pedro-revez-silva/shelfarr-v2/manifests/#{SHELFARR_DIGEST}"
    assert_includes log, "https://ghcr.io/v2/pedro-revez-silva/shelfarr-v2-libation/manifests/#{COMPANION_DIGEST}"
    log.lines.grep(/\Amanifest-/).each do |request|
      assert_includes request, "--head"
      assert_includes request, "Authorization: Bearer anonymous-token"
      %w[application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json
        application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json].each do |type|
        assert_includes request, type
      end
    end
    assert_not_includes log, "test-token"
  end

  test "a private or missing package stops the release before promotion and says how to make it public" do
    {
      { "token-shelfarr-v2-libation" => [ "403" ] } => [ COMPANION_IMAGE, "anonymous token request returned HTTP 403" ],
      { "token-shelfarr-v2" => [ "401" ] } => [ IMAGE, "anonymous token request returned HTTP 401" ],
      { "manifest-shelfarr-v2" => [ "404" ] } => [ IMAGE, "anonymous manifest request for #{SHELFARR_DIGEST} returned HTTP 404" ]
    }.each do |responses, (image, reason)|
      output, status, = run_visibility_gate(PUBLIC_REGISTRY.merge(responses))

      assert_not status.success?, output
      assert_includes output, "#{image} is not anonymously pullable: the #{reason}"
      assert_includes output, "In the GitHub package settings of #{image}, change its visibility to Public"
      assert_includes output, "give #{REPOSITORY} Write access under Manage Actions access, then re-run this workflow"
    end
  end

  test "both private packages are reported in one run" do
    output, status, = run_visibility_gate(PUBLIC_REGISTRY.merge("token-shelfarr-v2" => [ "403" ], "token-shelfarr-v2-libation" => [ "403" ]))

    assert_not status.success?, output
    assert_includes output, "#{IMAGE} is not anonymously pullable"
    assert_includes output, "#{COMPANION_IMAGE} is not anonymously pullable"
  end

  test "the visibility gate retries a few transient registry failures and then fails" do
    output, status, log = run_visibility_gate(PUBLIC_REGISTRY.merge("token-shelfarr-v2" => %w[503 network 200]))

    assert status.success?, output
    assert_equal 3, log.lines.count { |line| line.start_with?("token-shelfarr-v2 ") }
    assert_equal 2, log.lines.count { |line| line.start_with?("sleep ") }

    output, status, log = run_visibility_gate(PUBLIC_REGISTRY.merge("manifest-shelfarr-v2-libation" => %w[502 502 502 200]))

    assert_not status.success?, output
    assert_includes output, "#{COMPANION_IMAGE} could not be verified: the anonymous manifest request for #{COMPANION_DIGEST} " \
      "returned HTTP 502 after 3 attempts"
    assert_equal 3, log.lines.count { |line| line.start_with?("manifest-shelfarr-v2-libation ") }
  end

  test "a missing candidate digest is never treated as public" do
    output, status, log = run_visibility_gate(PUBLIC_REGISTRY, companion_digest: "")

    assert_not status.success?, output
    assert_includes output, "#{COMPANION_IMAGE} has no candidate digest to verify"
    assert_not_includes log, "shelfarr-v2-libation"
  end

  test "the release is verified only when GitHub's latest release is still a Shelfarr 1.x release or none exists" do
    passing = {
      [ [ "200" ], { "tag_name" => "v2026.12.07.1" } ] => "GitHub's latest release is still v2026.12.07.1",
      [ [ "404" ], { "message" => "Not Found" } ] => "This repository has no latest release",
      [ %w[503 network 200], { "tag_name" => "v2026.12.07.1" } ] => "GitHub's latest release is still v2026.12.07.1"
    }
    failing = {
      [ %w[503 503 503], {} ] => "HTTP 503 after 3 attempts",
      [ %w[network network network], {} ] => "HTTP 000 after 3 attempts",
      [ [ "500" ], {} ] => "HTTP 500 after 3 attempts",
      [ [ "403" ], { "message" => "Forbidden" } ] => "HTTP 403 after 3 attempts",
      [ [ "200" ], { "tag_name" => RELEASE_OUTPUTS.fetch("tag") } ] => "#{RELEASE_OUTPUTS.fetch('tag')} became GitHub's latest release",
      [ [ "200" ], { "tag_name" => "v2-2026.12.01.1" } ] => "v2-2026.12.01.1 became GitHub's latest release",
      [ [ "200" ], { "tag_name" => "android-release-v2026.11.8.1" } ] => "android-release-v2026.11.8.1 is not a Shelfarr 1.x release",
      [ [ "200" ], { "tag_name" => "" } ] => "GitHub's latest release has no tag name",
      [ [ "200" ], {} ] => "GitHub's latest release has no tag name"
    }

    passing.merge(failing).each do |(statuses, body), message|
      output, status, log = run_release_verification(statuses, body)

      assert_equal passing.key?([ statuses, body ]), status.success?, "#{statuses.inspect} #{body.inspect}: #{output}"
      assert_includes output, message
      assert_includes log, "Authorization: Bearer test-token"
      assert_includes log, "https://api.github.com/repos/#{REPOSITORY}/releases/latest"
    end
  end

  test "the release is not verified when its tag points elsewhere or its prerelease flag differs" do
    output, status, = run_release_verification([ "200" ], { "tag_name" => "v2026.12.07.1" }, tag_commit: "d" * 40)
    assert_not status.success?, output

    output, status, = run_release_verification([ "200" ], { "tag_name" => "v2026.12.07.1" }, prerelease: "false")
    assert_not status.success?, output
  end

  private

  def source_checkout(channel:, existing_tags:)
    checkout = File.join(@directory, "checkout-#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(checkout)
    %w[bin lib config].each { |directory| FileUtils.cp_r(Rails.root.join(directory), checkout) }
    File.write(File.join(checkout, "config/release_channel.yml"), "channel: #{channel}\nseries: \"2.0\"\nbranch: v2\n")
    git(checkout, "init", "--quiet", "--initial-branch", "v2")
    commit(checkout, "previous release")
    git(checkout, "tag", "v2026.01.05.1")
    existing_tags.each { |tag| git(checkout, "tag", tag) }
    File.write(File.join(checkout, "CHANGE"), "new work\n")
    commit(checkout, "new work")
    origin = "#{checkout}.git"
    git(@directory, "clone", "--quiet", "--bare", checkout, origin)
    git(checkout, "remote", "add", "origin", origin)
    checkout
  end

  def push_tags(checkout)
    git(checkout, "push", "--quiet", "--tags", "origin")
  end

  def commit(checkout, message)
    git(checkout, "add", "--all")
    git(checkout, "commit", "--quiet", "--allow-empty", "--message", message)
  end

  def plan(checkout)
    output, status, written = run_plan_step(checkout)
    assert status.success?, output
    written.lines.to_h { |line| line.chomp.split("=", 2) }
  end

  def run_plan_step(checkout, overrides = {})
    output_file = File.join(@directory, "plan-output-#{SecureRandom.hex(4)}")
    File.write(output_file, "")
    environment = workflow_environment.merge(overrides).merge("GITHUB_OUTPUT" => output_file, "GITHUB_REPOSITORY" => REPOSITORY)
    output, status = run_step(step("plan", "Plan release"), checkout, environment)
    [ output, status, File.read(output_file) ]
  end

  def workflow_environment
    @workflow.fetch("env").transform_values { |value| expand(value.to_s, {}) }
  end

  def image_tags(step_id, image_variable, outputs)
    metadata = step("docker", id: step_id).fetch("with")
    image = expand(metadata.fetch("images"), outputs).downcase
    assert_equal "${{ env.REGISTRY }}/${{ env.#{image_variable} }}", metadata.fetch("images")
    expand(metadata.fetch("tags"), outputs).lines.map(&:strip).reject(&:empty?).map do |line|
      "#{image}:#{line.delete_prefix('type=raw,value=')}"
    end
  end

  def create_release(checkout, outputs)
    output, status = run_publish_step(checkout, outputs)
    assert status.success?, output
    { arguments: File.read(File.join(@directory, "gh-arguments")).lines.map(&:chomp),
      body: File.read(File.join(checkout, "release-body.txt")) }
  end

  def run_publish_step(checkout, outputs)
    tools = File.join(@directory, "tools")
    FileUtils.mkdir_p(tools)
    arguments_file = File.join(@directory, "gh-arguments")
    File.write(File.join(tools, "gh"), <<~SH)
      #!/bin/sh
      for argument in "$@"; do printf '%s\\n' "$argument"; done > #{arguments_file}
    SH
    FileUtils.chmod(0o755, File.join(tools, "gh"))
    publish = step("publish-release", "Create tag and GitHub release after paired images")
    environment = publish.fetch("env").transform_values { |value| expand(value.to_s, outputs) }
    environment["GITHUB_REPOSITORY"] = REPOSITORY
    environment["PATH"] = "#{tools}:#{ENV.fetch('PATH')}"

    run_step(publish, checkout, environment)
  end

  def run_visibility_gate(responses, companion_digest: COMPANION_DIGEST)
    outputs = { "steps.shelfarr_candidate.outputs.digest" => SHELFARR_DIGEST,
      "steps.libation_candidate.outputs.digest" => companion_digest }
    gate = step("docker", "Verify both candidates are anonymously pullable")
    environment = workflow_environment.merge(gate.fetch("env").transform_values { |value| expand(value.to_s, outputs) })
    files = responses.merge(
      "token-shelfarr-v2.body" => '{"token":"anonymous-token"}',
      "token-shelfarr-v2-libation.body" => '{"token":"anonymous-token"}'
    )
    run_with_fake_services(gate, environment, files)
  end

  def run_release_verification(statuses, body, tag_commit: RELEASE_OUTPUTS.fetch("head_sha"),
    prerelease: RELEASE_OUTPUTS.fetch("prerelease"))
    verification = step("publish-release", "Verify release tag and release target")
    environment = verification.fetch("env").transform_values { |value| expand(value.to_s, RELEASE_OUTPUTS) }
    environment.merge!("GITHUB_API_URL" => "https://api.github.com", "FAKE_TAG_COMMIT" => tag_commit,
      "FAKE_PRERELEASE" => prerelease)
    run_with_fake_services(verification, environment, "latest" => statuses, "latest.body" => JSON.generate(body))
  end

  def run_with_fake_services(workflow_step, environment, files)
    tools = File.join(@directory, "services-#{SecureRandom.hex(4)}")
    responses = File.join(tools, "responses")
    log = File.join(tools, "requests.log")
    FileUtils.mkdir_p(responses)
    files.each do |name, content|
      File.write(File.join(responses, name), content.is_a?(Array) ? "#{content.join("\n")}\n" : content)
    end
    write_tool(tools, "curl", <<~'SH')
      output=""
      url=""
      previous=""
      for argument in "$@"; do
        if [ "$previous" = "--output" ]; then output="$argument"; fi
        case "$argument" in https://*) url="$argument" ;; esac
        previous="$argument"
      done
      case "$url" in
        *"/token?"*) repository="${url#*scope=repository:}"; repository="${repository%:pull}"; key="token-${repository##*/}" ;;
        *"/manifests/"*) repository="${url%/manifests/*}"; key="manifest-${repository##*/}" ;;
        *"/releases/latest") key="latest" ;;
        *) key="unexpected" ;;
      esac
      printf '%s %s\n' "$key" "$*" >> "$FAKE_LOG"
      file="$FAKE_RESPONSES/$key"
      if [ ! -f "$file" ]; then printf '000'; exit 7; fi
      status="$(head -n 1 "$file")"
      if [ "$(wc -l < "$file")" -gt 1 ]; then tail -n +2 "$file" > "$file.next" && mv "$file.next" "$file"; fi
      if [ "$status" = network ]; then printf '000'; exit 7; fi
      if [ -n "$output" ] && [ -f "$file.body" ]; then cat "$file.body" > "$output"; fi
      printf '%s' "$status"
    SH
    write_tool(tools, "sleep", %(printf 'sleep %s\n' "$1" >> "$FAKE_LOG"\n))
    write_tool(tools, "gh", <<~'SH')
      case "$1" in
        api) printf '%s\n' "$FAKE_TAG_COMMIT" ;;
        release) printf '%s\n' "$FAKE_PRERELEASE" ;;
        *) exit 1 ;;
      esac
    SH
    environment = environment.merge("GITHUB_REPOSITORY" => REPOSITORY, "PATH" => "#{tools}:#{ENV.fetch('PATH')}",
      "FAKE_RESPONSES" => responses, "FAKE_LOG" => log)

    output, status = run_step(workflow_step, @directory, environment)
    [ output, status, File.exist?(log) ? File.read(log) : "" ]
  end

  def write_tool(directory, name, body)
    path = File.join(directory, name)
    File.write(path, "#!/bin/sh\n#{body}")
    FileUtils.chmod(0o755, path)
  end

  def step(job, name = nil, id: nil)
    @workflow.dig("jobs", job, "steps").find { |candidate| name ? candidate["name"] == name : candidate["id"] == id } ||
      flunk("#{job} has no step #{name || id}")
  end

  def expand(text, outputs)
    text.gsub(/\$\{\{\s*([^}]+?)\s*\}\}/) do
      expression = Regexp.last_match(1)
      case expression
      when /\Aneeds\.plan\.outputs\.(\w+)\z/ then outputs.fetch(Regexp.last_match(1))
      when "secrets.GITHUB_TOKEN" then "test-token"
      when "github.repository" then REPOSITORY
      when /\Aenv\.(\w+)\z/ then workflow_environment.fetch(Regexp.last_match(1))
      when /\Asteps\.\w+\.outputs\.\w+\z/ then outputs.fetch(expression)
      else flunk("Unexpected workflow expression #{expression}")
      end
    end
  end

  def run_step(step, checkout, environment)
    Open3.capture2e(git_environment.merge(environment), "bash", "--noprofile", "--norc", "-eo", "pipefail", "-c",
      step.fetch("run"), chdir: checkout)
  end

  def git(directory, *arguments)
    output, status = Open3.capture2e(git_environment, "git", *arguments, chdir: directory)
    assert status.success?, output
    output.strip
  end

  def git_environment
    {
      "GIT_CONFIG_GLOBAL" => File::NULL,
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_AUTHOR_NAME" => "Release Test",
      "GIT_AUTHOR_EMAIL" => "release-test@example.invalid",
      "GIT_COMMITTER_NAME" => "Release Test",
      "GIT_COMMITTER_EMAIL" => "release-test@example.invalid"
    }
  end
end
