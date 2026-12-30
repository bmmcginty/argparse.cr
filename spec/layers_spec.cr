require "./spec_helper"

private def layer_values(**pairs) : Argparse::Namespace
  result = Hash(String, Argparse::Value).new
  pairs.each { |key, value| result[key.to_s] = value }
  Argparse::Namespace.new(result)
end

private def with_settings_file(contents : String, &block : String ->)
  path = File.join(Dir.tempdir, "argparse-layers-#{Process.pid}-#{Random.rand(1_000_000)}")
  File.write(path, contents)
  begin
    yield path
  ensure
    File.delete(path) rescue nil
  end
end

private def layer_parser : Argparse::ArgumentParser
  parser = Argparse::ArgumentParser.new(prog: "demo", env_prefix: "DEMO_", exit_on_error: false)
  parser.add_argument("--browser", env: "TAWB_BROWSER", choices: ["chromium", "firefox"], default: "chromium")
  parser.add_argument("--port", type: "int", default: 8080_i64)
  parser.add_argument("--host", default: "localhost")
  parser
end

describe "argument layers" do
  it "gives earlier layers precedence by destination" do
    with_settings_file("browser firefox\nport 7000\nhost settings-host\n") do |path|
      parser = layer_parser
      env = Argparse::Environment.new({
        "TAWB_BROWSER" => "firefox",
        "DEMO_PORT"    => "8000",
        "DEMO_HOST"    => "env-host",
      })
      settings = Argparse::SettingsFile.new(path)

      namespace = parser.parse_args(["--browser", "chromium"], env, settings)
      namespace.should eq(layer_values(browser: "chromium", port: 8000_i64, host: "env-host"))
      namespace.source(:browser).should eq("the command line")
      namespace.source(:port).should eq("DEMO_PORT")
      namespace.source(:host).should eq("DEMO_HOST")
      namespace.provided?(:browser).should be_true
      namespace.defaulted?(:browser).should be_false
    end
  end

  it "uses settings and defaults when higher layers do not provide a value" do
    with_settings_file("port 7000\nhost settings-host\n") do |path|
      parser = layer_parser
      namespace = parser.parse_args([] of String, Argparse::SettingsFile.new(path))
      namespace.should eq(layer_values(browser: "chromium", port: 7000_i64, host: "settings-host"))
      namespace.source(:browser).should eq("default")
      namespace.defaulted?(:browser).should be_true
      namespace.source(:port).should eq("#{path}:1")
      namespace.source(:host).should eq("#{path}:2")
    end
  end

  it "does not convert or validate an overridden lower-priority value" do
    with_settings_file("port 7000\n") do |path|
      parser = layer_parser
      env = Argparse::Environment.new({"DEMO_PORT" => "not-an-int"})
      namespace = parser.parse_args(["--port", "9000"], env, Argparse::SettingsFile.new(path))
      namespace.int(:port).should eq(9000_i64)
      namespace.source(:port).should eq("the command line")
    end
  end

  it "reports conversion errors for the winning value" do
    parser = layer_parser
    env = Argparse::Environment.new({"DEMO_PORT" => "not-an-int"})
    expect_raises(Argparse::ArgumentError, "argument --port: invalid int value: 'not-an-int'") do
      parser.parse_args([] of String, env)
    end
  end

  it "supports all four parse entry points with layers" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--port", type: "int", env: "PORT", default: 8080_i64)
    parser.add_argument("files", nargs: "*")
    env = Argparse::Environment.new({"PORT" => "9000"})

    parser.parse_args(["a"], env).should eq(layer_values(port: 9000_i64, files: ["a"] of Argparse::Value))
    ns, extras = parser.parse_known_args(["a"], env)
    ns.should eq(layer_values(port: 9000_i64, files: ["a"] of Argparse::Value))
    extras.should be_empty
    parser.parse_intermixed_args(["a", "b"], env).should eq(
      layer_values(port: 9000_i64, files: ["a", "b"] of Argparse::Value))
    ns, extras = parser.parse_known_intermixed_args(["a", "b"], env)
    ns.should eq(layer_values(port: 9000_i64, files: ["a", "b"] of Argparse::Value))
    extras.should be_empty
  end

  it "keeps repeated occurrences within the winning layer but not across layers" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--include", action: "append")
    env = Argparse::Environment.new({"INCLUDE" => "from-env"})
    namespace = parser.parse_args(
      ["--include", "a", "--include", "b"],
      ["--include", "from-array"],
      env,
      ["--include", "from-settings"])
    namespace["include"].should eq(["a", "b"] of Argparse::Value)
    namespace.sources_for(:include).should eq(["the command line"])
  end

  it "replaces count and append values across lower layers" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("-v", "--verbose", action: "count", env: "VERBOSE")
    parser.add_argument("--tag", action: "append", env: "TAG")
    env = Argparse::Environment.new({"VERBOSE" => "yes", "TAG" => "from-env"})
    namespace = parser.parse_args(["-v"], env, ["--tag", "from-array"])
    namespace.int(:verbose).should eq(1_i64)
    namespace.array(:tag).should eq(["from-env"] of Argparse::Value)
    namespace.source(:verbose).should eq("the command line")
    namespace.source(:tag).should eq("TAG")
  end

  it "allows a lower layer to satisfy a required argument" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--token", required: true)
    namespace = parser.parse_args([] of String, ["--token", "from-array"])
    namespace.string(:token).should eq("from-array")
    expect_raises(Argparse::ArgumentError, "the following arguments are required: --token") do
      parser.parse_args([] of String)
    end
  end

  it "resolves mutually exclusive groups by layer and rejects same-layer conflicts" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    group = parser.add_mutually_exclusive_group(required: true)
    group.add_argument("--tcp", action: "store_true")
    group.add_argument("--udp", action: "store_true")

    namespace = parser.parse_args(["--tcp"], ["--udp"])
    namespace.should eq(layer_values(tcp: true, udp: false))
    namespace.source(:tcp).should eq("the command line")

    expect_raises(Argparse::ArgumentError, "argument --udp: not allowed with argument --tcp") do
      parser.parse_args(["--tcp", "--udp"])
    end
    expect_raises(Argparse::ArgumentError, "argument --udp: not allowed with argument --tcp") do
      parser.parse_args([] of String, ["--tcp", "--udp"])
    end
  end

  it "keeps unknown lower-layer options as extras only for known-args parsing" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--known")
    expect_raises(Argparse::ArgumentError, "unrecognized arguments: --typo") do
      parser.parse_args([] of String, ["--typo", "x"])
    end
    namespace, extras = parser.parse_known_args([] of String, ["--known", "ok", "--typo", "x"])
    namespace.string(:known).should eq("ok")
    extras.should eq(["--typo", "x"])
  end
end

describe "environment source" do
  it "parses documented boolean spellings case-insensitively" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--cache", action: "store_true", env: "CACHE")
    {"true", "TRUE", "yes", "on", "1"}.each do |value|
      parser.parse_args([] of String, Argparse::Environment.new({"CACHE" => value}))["cache"].should eq(true)
    end
    {"false", "FALSE", "no", "off", "0"}.each do |value|
      parser.parse_args([] of String, Argparse::Environment.new({"CACHE" => value}))["cache"].should eq(false)
    end
  end

  it "rejects unrecognized environment booleans unless overridden by a higher layer" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--cache", action: "store_true", env: "CACHE")
    expect_raises(Argparse::ArgumentError, "argument --cache: invalid boolean value 'maybe'") do
      parser.parse_args([] of String, Argparse::Environment.new({"CACHE" => "maybe"}))
    end
    namespace = parser.parse_args(["--cache"],
      Argparse::Environment.new({"CACHE" => "maybe"}))
    namespace.bool(:cache).should eq(true)
    namespace.source(:cache).should eq("the command line")
  end

  it "allows explicit false to override a lower-priority true" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--cache", action: "store_true", env: "CACHE")
    namespace = parser.parse_args(
      [] of String,
      Argparse::Environment.new({"CACHE" => "false"}),
      ["--cache"])
    namespace.bool(:cache).should eq(false)
    namespace.source(:cache).should eq("CACHE")
  end

  it "interprets environment booleans as destination values for store_false" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--no-cache", action: "store_false", dest: "cache", env: "CACHE")
    parser.parse_args([] of String, Argparse::Environment.new({"CACHE" => "false"}))["cache"].should eq(false)
    parser.parse_args([] of String, Argparse::Environment.new({"CACHE" => "true"}))["cache"].should eq(true)
  end

  it "derives environment names from env_prefix and permits opting out" do
    parser = Argparse::ArgumentParser.new(prog: "demo", env_prefix: "APP_", exit_on_error: false)
    parser.add_argument("--port-start", type: "int")
    parser.add_argument("--secret", env: false, default: "default-secret")
    env = Argparse::Environment.new({"APP_PORT_START" => "9000", "APP_SECRET" => "leaked"})
    namespace = parser.parse_args([] of String, env)
    namespace.int(:port_start).should eq(9000_i64)
    namespace.string(:secret).should eq("default-secret")
  end

  it "derives environment names from public argument names rather than dest" do
    parser = Argparse::ArgumentParser.new(prog: "demo", env_prefix: "APP_", exit_on_error: false)
    parser.add_argument("--a-b", dest: "internal_value")
    parser.add_argument("--first", "--second", dest: "alias_value")
    parser.add_argument("-f", dest: "short_value")
    parser.add_argument("positional")
    env = Argparse::Environment.new({
      "APP_A_B"          => "from-option",
      "APP_FIRST"        => "from-alias",
      "APP_F"            => "from-short",
      "APP_POSITIONAL"   => "from-positional",
      "APP_INTERNAL_VALUE" => "wrong",
    })
    namespace = parser.parse_args([] of String, env)
    namespace.string(:internal_value).should eq("from-option")
    namespace.string(:alias_value).should eq("from-alias")
    namespace.string(:short_value).should eq("from-short")
    namespace.string(:positional).should eq("from-positional")
    namespace.source(:internal_value).should eq("APP_A_B")
  end

  it "supports a separator for repeated and multi-value environment arguments" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--include", action: "append", env: "INCLUDE", env_separator: ":")
    parser.add_argument("--point", nargs: 2, type: "int", env: "POINT", env_separator: ",")
    namespace = parser.parse_args([] of String,
      Argparse::Environment.new({"INCLUDE" => "one:two:three", "POINT" => "1,2"}))
    namespace.array(:include).should eq(["one", "two", "three"] of Argparse::Value)
    namespace.array(:point).should eq([1_i64, 2_i64] of Argparse::Value)
    namespace.sources_for(:include).should eq(["INCLUDE"])
  end
end

describe "settings files" do
  it "parses comments, blank lines, flags, whitespace values, and empty values" do
    with_settings_file("# comment\n\nverbose\nprofile My Work Profile\nempty=\n") do |path|
      parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
      parser.add_argument("--verbose", action: "store_true")
      parser.add_argument("--profile")
      parser.add_argument("--empty")
      namespace = parser.parse_args([] of String, Argparse::SettingsFile.new(path))
      namespace.should eq(layer_values(verbose: true, profile: "My Work Profile", empty: ""))
      namespace.source(:profile).should eq("#{path}:4")
      namespace.source(:empty).should eq("#{path}:5")
    end
  end

  it "treats lines after -- as positional arguments" do
    with_settings_file("--\n/a\n/b c\n") do |path|
      parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
      parser.add_argument("files", nargs: "*")
      namespace = parser.parse_args([] of String, Argparse::SettingsFile.new(path))
      namespace.array(:files).should eq(["/a", "/b c"] of Argparse::Value)
      namespace.source(:files).should eq("#{path}:2")
    end
  end

  it "can mark a settings file optional" do
    missing = File.join(Dir.tempdir, "argparse-missing-#{Process.pid}")
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--port", default: "8080")
    parser.parse_args([] of String, Argparse::SettingsFile.new(missing, optional: true)).string(:port).should eq("8080")
    expect_raises(Argparse::ArgumentError, /argument file not found/) do
      parser.parse_args([] of String, Argparse::SettingsFile.new(missing))
    end
  end
end

private class CustomLayerSource < Argparse::Source
  def initialize(@entries : Array(Argparse::SourceEntry))
  end

  def entries(parser : Argparse::ArgumentParser) : Array(Argparse::SourceEntry)
    @entries
  end
end

describe "custom sources and provenance" do
  it "accepts a metadata-aware custom source" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--port", type: "int", default: 8080_i64)
    source = CustomLayerSource.new([
      Argparse::Token.new("--port", "custom:line-7"),
      Argparse::Token.new("9000", "custom:line-7"),
    ] of Argparse::SourceEntry)
    namespace = parser.parse_args([] of String, source)
    namespace.int(:port).should eq(9000_i64)
    namespace.source(:port).should eq("custom:line-7")
    namespace.provided?(:port).should be_true
  end

  it "works with plain Enumerable(String) layers and tracks defaults" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--port", type: "int", default: 8080_i64)
    namespace = parser.parse_args([] of String, ["--port", "9000"])
    namespace.int(:port).should eq(9000_i64)
    namespace.provided?(:port).should be_true
    namespace.source(:port).should be_nil

    defaults = parser.parse_args([] of String)
    defaults.source(:port).should eq("default")
    defaults.defaulted?(:port).should be_true
    defaults.provided?(:port).should be_false
  end

  it "supports ENV directly" do
    parser = Argparse::ArgumentParser.new(prog: "demo", exit_on_error: false)
    parser.add_argument("--path")
    parser.parse_args([] of String, Argparse::Environment.new(ENV)).should be_a(Argparse::Namespace)
  end
end
