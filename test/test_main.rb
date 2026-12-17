# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'
require 'json'
require 'date'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

# Top-level execution in main.rb is guarded by `if __FILE__ == $PROGRAM_NAME`,
# so requiring it only defines the functions.
require MAIN_RB

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end


# ─── Helpers ──────────────────────────────────────────────────────────────────

REQUIRED_ENV_KEYS = %w[
  AC_TESTINIUM_APP_PATH
  AC_TESTINIUM_USERNAME
  AC_TESTINIUM_PASSWORD
  AC_TESTINIUM_PLAN_ID
  AC_TESTINIUM_PROJECT_ID
  AC_TESTINIUM_COMPANY_ID
  AC_ENV_FILE_PATH
  AC_TESTINIUM_MAX_API_RETRY_COUNT
  AC_TESTINIUM_TIMEOUT
].freeze

# Builds a real Net::HTTPResponse subclass instance (so `kind_of?` checks in
# main.rb behave as in production) with a preset body. Nothing is sent.
def http_response(klass, code, body)
  res = klass.new('1.1', code.to_s, 'stub')
  res.instance_variable_set(:@read, true)
  res.instance_variable_set(:@body, body)
  res
end

def ok(body)            = http_response(Net::HTTPOK, 200, body.is_a?(String) ? body : JSON.dump(body))
def unauthorized(body)  = http_response(Net::HTTPUnauthorized, 401, JSON.dump(body))
def not_found(body)     = http_response(Net::HTTPNotFound, 404, JSON.dump(body))
def server_error(body)  = http_response(Net::HTTPInternalServerError, 500, JSON.dump(body))

# Replaces Net::HTTP.start with a fake connection that returns the given
# responses in order and records every request it receives.
def stub_http(*responses)
  requests = []
  queue = responses.dup
  allow(Net::HTTP).to receive(:start) do |host, port, opts = {}, &block|
    http = Object.new
    http.define_singleton_method(:request) do |req|
      requests << { host: host, port: port, opts: opts, req: req }
      raise 'stub_http: no more stubbed responses' if queue.empty?

      queue.shift
    end
    block.call(http)
  end
  requests
end

def stdout_text = $stdout.string

# Run main.rb in a subprocess. Every AC_* variable main.rb reads starts unset
# (a nil value unsets it in the child), then `env` is merged on top.
def run_main(env = {})
  clean_env = (REQUIRED_ENV_KEYS + ['AC_TESTINIUM_MAX_FAIL_PERCENTAGE']).to_h { |k| [k, nil] }
  Open3.capture3(clean_env.merge(env), "ruby #{MAIN_RB}")
end

# ─── Global test setup ────────────────────────────────────────────────────────

RSpec.configure do |config|
  # Silence the component's console output and make it inspectable.
  config.around(:each) do |example|
    orig_out = $stdout
    orig_err = $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    begin
      example.run
    ensure
      $stdout = orig_out
      $stderr = orig_err
    end
  end

  # Defaults for the globals main.rb normally fills from ENV.
  # Any unstubbed HTTP call fails loudly instead of reaching Testinium.
  config.before(:each) do
    @tmpdir = Dir.mktmpdir('testinium_test')
    app_path = File.join(@tmpdir, 'MyApp.apk')
    File.write(app_path, 'fake-apk')

    $file                     = app_path
    $file_name                = File.basename(app_path)
    $file_name_str            = $file_name.to_s
    $extension                = File.extname($file_name)
    $username                 = 'user@example.com'
    $password                 = 'secret'
    $plan_id                  = '111'
    $project_id               = '222'
    $company_id               = '333'
    $ac_max_failure_percentage = 0
    $env_file_path            = File.join(@tmpdir, 'env')
    $each_api_max_retry_count = 3
    $end_time                 = DateTime.now + 1
    $time_period              = 30

    allow(Net::HTTP).to receive(:start).and_raise('Real network access is not allowed in tests')
    allow(self).to receive(:sleep)
  end

  config.after(:each) do
    FileUtils.rm_rf(@tmpdir) if @tmpdir
  end
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe '#env_has_key' do
  around do |example|
    old = ENV['_TESTINIUM_TEST_VAR']
    example.run
  ensure
    old.nil? ? ENV.delete('_TESTINIUM_TEST_VAR') : ENV['_TESTINIUM_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TESTINIUM_TEST_VAR'] = 'hello'
    expect(env_has_key('_TESTINIUM_TEST_VAR')).to eq('hello')
  end

  it 'aborts with a "Missing" message when the key is not set' do
    ENV.delete('_TESTINIUM_TEST_VAR')
    expect { env_has_key('_TESTINIUM_TEST_VAR') }
      .to raise_error(SystemExit) { |e| expect(e.message).to eq('Missing _TESTINIUM_TEST_VAR.') }
  end

  it 'aborts when the value is an empty string' do
    ENV['_TESTINIUM_TEST_VAR'] = ''
    expect { env_has_key('_TESTINIUM_TEST_VAR') }
      .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_parsed_response' do
  it 'parses JSON with symbolized keys' do
    expect(get_parsed_response('{"access_token":"abc","nested":{"a":1}}'))
      .to eq(access_token: 'abc', nested: { a: 1 })
  end

  it 'exits when the response is nil' do
    expect { get_parsed_response(nil) }.to raise_error(SystemExit)
    expect(stdout_text).to include('JSON was expected')
  end

  it 'exits when the response is an empty string' do
    expect { get_parsed_response('') }.to raise_error(SystemExit)
  end

  it 'exits and echoes the body when the response is not JSON' do
    expect { get_parsed_response('<html>Bad Gateway</html>') }.to raise_error(SystemExit)
    expect(stdout_text).to include('<html>Bad Gateway</html>')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#calc_percent' do
  it 'returns the percentage of numerator over denominator' do
    expect(calc_percent(1, 4)).to eq(25.0)
  end

  it 'returns 0 when the denominator is 0' do
    expect(calc_percent(5, 0)).to eq(0)
  end

  it 'exits when the denominator is negative' do
    expect { calc_percent(1, -1) }.to raise_error(SystemExit)
    expect(stdout_text).to include('Invalid numerator or denominator numbers')
  end

  it 'raises with context when an argument is nil' do
    expect { calc_percent(nil, 10) }.to raise_error(ArgumentError, /numerator: nil/)
    expect { calc_percent(1, nil) }.to raise_error(ArgumentError, /denominator: nil/)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_timeout' do
  it 'returns without exiting when the end time is in the future' do
    $end_time = DateTime.now + 1
    expect { check_timeout }.not_to raise_error
  end

  it 'exits with a timeout message when the end time has passed' do
    $end_time = DateTime.now - 1
    expect { check_timeout }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(stdout_text).to include('AC_TESTINIUM_TIMEOUT')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#is_count_less_than_max_api_retry' do
  before { $each_api_max_retry_count = 3 }

  it 'returns true when count is below the max retry count' do
    expect(is_count_less_than_max_api_retry(2)).to be(true)
  end

  it 'returns false when count equals the max retry count' do
    expect(is_count_less_than_max_api_retry(3)).to be(false)
  end

  it 'returns false for every count when the max retry count is 0' do
    $each_api_max_retry_count = 0
    expect(is_count_less_than_max_api_retry(0)).to be(false)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#login' do
  it 'returns the access token and posts credentials to the Testinium auth endpoint' do
    requests = stub_http(ok(access_token: 'tok-123'))

    expect(login).to eq('tok-123')
    expect(requests.size).to eq(1)
    r = requests.first
    expect(r[:host]).to eq('account.testinium.com')
    expect(r[:opts]).to include(use_ssl: true)
    expect(r[:req]).to be_a(Net::HTTP::Post)
    expect(r[:req].path).to eq('/uaa/oauth/token')
    expect(URI.decode_www_form(r[:req].body).to_h)
      .to eq('grant_type' => 'password', 'username' => 'user@example.com', 'password' => 'secret')
  end

  it 'retries after a 401 and succeeds on the next attempt' do
    requests = stub_http(unauthorized(error_description: 'Bad credentials'), ok(access_token: 'tok'))
    expect(login).to eq('tok')
    expect(requests.size).to eq(2)
    expect(stdout_text).to include('Bad credentials')
  end

  it 'exits after exhausting retries on server errors' do
    requests = stub_http(server_error(error: 'boom'), server_error(error: 'boom'))
    expect { login }.to raise_error(SystemExit)
    expect(requests.size).to eq(2)
    expect(stdout_text).to include('Error while signing in')
  end

  it 'exits without sending a request when the max retry count is 1' do
    $each_api_max_retry_count = 1
    expect { login }.to raise_error(SystemExit)
    expect(Net::HTTP).not_to have_received(:start)
  end

  it 'exits when the timeout has already passed' do
    $end_time = DateTime.now - 1
    expect { login }.to raise_error(SystemExit)
    expect(Net::HTTP).not_to have_received(:start)
  end

  it 'exits when a successful response is not JSON' do
    stub_http(ok('not-json'))
    expect { login }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_status' do
  it 'returns once the plan is no longer running' do
    requests = stub_http(ok(running: false))
    expect(check_status('tok')).to be_nil
    r = requests.first
    expect(r[:host]).to eq('testinium.io')
    expect(r[:req]).to be_a(Net::HTTP::Get)
    expect(r[:req].path).to eq('/Testinium.RestApi/api/plans/111/checkIsRunning')
    expect(r[:req]['Authorization']).to eq('Bearer tok')
    expect(r[:req]['current-company-id']).to eq('333')
  end

  it 'polls (sleeping between calls) while the plan is running' do
    requests = stub_http(ok(running: true), ok(running: true), ok(running: false))
    check_status('tok')
    expect(requests.size).to eq(3)
    expect(self).to have_received(:sleep).with(30).twice
  end

  it 'exits after exhausting retries on client errors' do
    stub_http(not_found(message: 'Plan not found'), not_found(message: 'Plan not found'))
    expect { check_status('tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Plan not found')
  end

  it 'exits after exhausting retries on server errors' do
    stub_http(server_error(error: 'x'), server_error(error: 'x'))
    expect { check_status('tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Error while checking plan status')
  end

  it 'exits when the response body is empty' do
    stub_http(ok(''))
    expect { check_status(nil) }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#find_project' do
  let(:project) { { id: 222, project_name: 'Demo' } }

  it 'returns the parsed project' do
    requests = stub_http(ok(project))
    expect(find_project('tok')).to eq(project)
    expect(requests.first[:req].path).to eq('/Testinium.RestApi/api/projects/222')
  end

  it 'retries after a server error and then succeeds' do
    requests = stub_http(server_error(error: 'x'), ok(project))
    expect(find_project('tok')).to eq(project)
    expect(requests.size).to eq(2)
  end

  it 'exits after exhausting retries on client errors' do
    stub_http(not_found(message: 'Project not found'), not_found(message: 'Project not found'))
    expect { find_project('tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Project not found')
  end

  it 'exits when the response body is empty' do
    stub_http(ok(''))
    expect { find_project(nil) }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#upload' do
  let(:file_response) { { file_token: 'ft-1', meta_data: { bundle: 'x' } } }

  it 'uploads the build as multipart form data and returns the parsed response' do
    requests = stub_http(ok(file_response))
    expect(upload('tok')).to eq(file_response)
    r = requests.first
    expect(r[:req]).to be_a(Net::HTTP::Post)
    expect(r[:req].path).to eq('/Testinium.RestApi/api/file/upload')
    expect(r[:req]['Authorization']).to eq('Bearer tok')
  end

  it 'retries after a server error and then succeeds' do
    requests = stub_http(server_error(error: 'x'), ok(file_response))
    expect(upload('tok')).to eq(file_response)
    expect(requests.size).to eq(2)
  end

  it 'exits after exhausting retries on client errors' do
    stub_http(not_found(message: 'Upload rejected'), not_found(message: 'Upload rejected'))
    expect { upload('tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Upload rejected')
  end

  it 'exits when the response body is empty' do
    stub_http(ok(''))
    expect { upload(nil) }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#update_project' do
  let(:project) do
    {
      id: 222, test_framework: 'APPIUM', test_runner_tool: 'MAVEN',
      repository_path: 'repo', test_file_type: 'JAR', project_name: 'Demo', ios_app_hash: 'h'
    }
  end
  let(:file_response) { { file_token: 'ft-1', meta_data: { bundle: 'x' } } }

  def sent_body(requests) = JSON.parse(requests.first[:req].body)

  it 'sends android fields for an .apk build and returns the parsed response' do
    requests = stub_http(ok(id: 222))
    expect(update_project(project, file_response, 'tok')).to eq(id: 222)

    r = requests.first
    expect(r[:req]).to be_a(Net::HTTP::Put)
    expect(r[:req].path).to eq('/Testinium.RestApi/api/projects/222')
    body = sent_body(requests)
    expect(body).to include('enabled' => true, 'project_name' => 'Demo',
                            'android_mobile_app' => 'MyApp.apk', 'android_file_token' => 'ft-1')
    expect(body).not_to have_key('ios_file_token')
  end

  it 'sends iOS fields for an .ipa build' do
    $file_name_str = 'MyApp.ipa'
    $extension     = '.ipa'
    requests = stub_http(ok(id: 222))
    update_project(project, file_response, 'tok')

    expect(sent_body(requests)).to include('ios_mobile_app' => 'MyApp.ipa', 'ios_file_token' => 'ft-1',
                                           'ios_app_hash' => 'h', 'ios_meta' => { 'bundle' => 'x' })
  end

  it 'raises for an unsupported file extension without calling the API' do
    $extension = '.zip'
    expect { update_project(project, file_response, 'tok') }.to raise_error(RuntimeError, /\.apk files and \.ipa/)
    expect(Net::HTTP).not_to have_received(:start)
  end

  it 'raises when the upload response has no file token' do
    expect { update_project(project, { meta_data: nil }, 'tok') }
      .to raise_error(RuntimeError, 'Upload error. File token not found.')
  end

  it 'raises with context when the upload response is nil' do
    expect { update_project(project, nil, 'tok') }.to raise_error(RuntimeError, /Upload error.*nil/)
  end

  it 'raises with context when the project is nil' do
    expect { update_project(nil, file_response, 'tok') }.to raise_error(RuntimeError, /Project not found.*nil/)
  end

  it 'retries after a server error and then succeeds' do
    requests = stub_http(server_error(error: 'x'), ok(id: 222))
    expect(update_project(project, file_response, 'tok')).to eq(id: 222)
    expect(requests.size).to eq(2)
  end

  it 'exits after exhausting retries on client errors' do
    stub_http(not_found(message: 'Update failed'), not_found(message: 'Update failed'))
    expect { update_project(project, file_response, 'tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Update failed')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#start' do
  it 'returns the execution id' do
    requests = stub_http(ok(execution_id: 999))
    expect(start('tok')).to eq(999)
    expect(requests.first[:req].path).to eq('/Testinium.RestApi/api/plans/111/run')
  end

  it 'retries after a server error and then succeeds' do
    requests = stub_http(server_error(error: 'x'), ok(execution_id: 999))
    expect(start('tok')).to eq(999)
    expect(requests.size).to eq(2)
  end

  it 'exits after exhausting retries on client errors' do
    stub_http(not_found(message: 'Plan is busy'), not_found(message: 'Plan is busy'))
    expect { start('tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Plan is busy')
  end

  it 'exits when the response body is empty' do
    stub_http(ok(''))
    expect { start(nil) }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_report' do
  def report(summary) = ok(result_summary: summary, test_result_status_counts: { total: 1 })
  def env_file = File.read($env_file_path)

  it 'writes the summary output variables to AC_ENV_FILE_PATH' do
    requests = stub_http(report(FAILURE: 1, SUCCESS: 9))
    expect(get_report(999, 'tok')).to be_nil

    expect(requests.first[:req].path).to eq('/Testinium.RestApi/api/executions/999')
    expect(env_file).to eq(<<~ENV)
      AC_TESTINIUM_RESULT_FAILURE_SUMMARY=1
      AC_TESTINIUM_RESULT_ERROR_SUMMARY=0
      AC_TESTINIUM_RESULT_SUCCESS_SUMMARY=9
    ENV
  end

  it 'appends to an existing env file' do
    File.write($env_file_path, "EXISTING=1\n")
    stub_http(report(SUCCESS: 2))
    get_report(999, 'tok')
    expect(env_file).to start_with("EXISTING=1\n")
  end

  it 'only warns when AC_TESTINIUM_MAX_FAIL_PERCENTAGE is 0' do
    $ac_max_failure_percentage = 0
    stub_http(report(FAILURE: 10))
    expect { get_report(999, 'tok') }.not_to raise_error
    expect(stdout_text).to include('To calculate the failure rate')
  end

  it 'continues when the failure rate is below the maximum' do
    $ac_max_failure_percentage = 50
    stub_http(report(FAILURE: 1, SUCCESS: 9))
    expect { get_report(999, 'tok') }.not_to raise_error
    expect(stdout_text).to include('Number of failures is below the maximum rate')
  end

  it 'exits when the failure rate reaches the maximum' do
    $ac_max_failure_percentage = 50
    stub_http(report(FAILURE: 5, SUCCESS: 5))
    expect { get_report(999, 'tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('exceeded the maximum rate')
    expect(env_file).to include('AC_TESTINIUM_RESULT_FAILURE_SUMMARY=5')
  end

  it 'exits when the summary contains errors and failures' do
    $ac_max_failure_percentage = 90
    stub_http(report(FAILURE: 1, ERROR: 1, SUCCESS: 98))
    expect { get_report(999, 'tok') }.to raise_error(SystemExit)
  end

  it 'raises with context when result_summary is missing' do
    stub_http(ok(test_result_status_counts: {}))
    expect { get_report(999, 'tok') }.to raise_error(RuntimeError, /result_summary not found.*execution 999/)
  end

  it 'raises with context when the report body is JSON null' do
    stub_http(ok('null'))
    expect { get_report(999, 'tok') }.to raise_error(RuntimeError, /result_summary not found/)
  end

  it 'exits after exhausting retries on client errors' do
    stub_http(not_found(message: 'Execution not found'), not_found(message: 'Execution not found'))
    expect { get_report(999, 'tok') }.to raise_error(SystemExit)
    expect(stdout_text).to include('Execution not found')
  end

  it 'exits after exhausting retries on server errors' do
    stub_http(server_error(error: 'x'), server_error(error: 'x'))
    expect { get_report(999, 'tok') }.to raise_error(SystemExit)
    expect(File.exist?($env_file_path)).to be(false)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'ENV validation' do
  # Required inputs are valid; AC_TESTINIUM_TIMEOUT is negative so the first
  # check_timeout() inside login() exits before any HTTP request is built.
  # No network access happens in these subprocess runs.
  let(:valid_env) do
    {
      'AC_TESTINIUM_APP_PATH'            => File.join(@tmpdir, 'MyApp.apk'),
      'AC_TESTINIUM_USERNAME'            => 'user',
      'AC_TESTINIUM_PASSWORD'            => 'pass',
      'AC_TESTINIUM_PLAN_ID'             => '1',
      'AC_TESTINIUM_PROJECT_ID'          => '2',
      'AC_TESTINIUM_COMPANY_ID'          => '3',
      'AC_ENV_FILE_PATH'                 => File.join(@tmpdir, 'env'),
      'AC_TESTINIUM_MAX_API_RETRY_COUNT' => '3',
      'AC_TESTINIUM_TIMEOUT'             => '-1'
    }
  end

  it 'passes validation with all required inputs and stops at the timeout check' do
    out, err, status = run_main(valid_env.merge('AC_TESTINIUM_MAX_FAIL_PERCENTAGE' => '10'))
    expect(status.exitstatus).to eq(1)
    expect(err).not_to include('Missing')
    expect(out).to include('Logging in to Testinium...')
    expect(out).to include('timeout exceeded')
  end

  REQUIRED_ENV_KEYS.each do |key|
    { 'missing' => nil, 'empty' => '' }.each do |label, value|
      it "fails when #{key} is #{label}" do
        _out, err, status = run_main(valid_env.merge(key => value))
        expect(status.exitstatus).not_to eq(0)
        expect(err).to include("Missing #{key}.")
      end
    end
  end

  # AC_TESTINIUM_MAX_FAIL_PERCENTAGE is optional (isRequired: false in
  # component.yaml): missing or empty must not stop the step at validation.
  { 'missing' => nil, 'empty' => '' }.each do |label, value|
    it "does not fail validation when AC_TESTINIUM_MAX_FAIL_PERCENTAGE is #{label}" do
      out, err, status = run_main(valid_env.merge('AC_TESTINIUM_MAX_FAIL_PERCENTAGE' => value))
      expect(status.exitstatus).not_to eq(0) # stopped by the timeout check, not by validation
      expect(err).not_to include('AC_TESTINIUM_MAX_FAIL_PERCENTAGE')
      expect(err).not_to include('Missing')
      expect(out).to include('Logging in to Testinium...')
    end
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  data      = data[:lines] if data.is_a?(Hash)
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
