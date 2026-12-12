# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

FAKE_API_KEY = 'fake_api_key'
SAMPLE_YAML_FILE = './spec/support/monitorio.yaml'
BAD_CONFIG_YAML_FILE = './spec/support/bad_config.yaml'

MONITOR = {
  type: 'job',
  key: 'a-test_key',
  schedule: '* * * * *',
  assertions: [
      'metric.duration < 10 seconds'
  ]
}

MONITOR_2 = MONITOR.clone
MONITOR_2[:key] = 'another-test-key'


RSpec.describe Monitorio do

  describe '#configure' do
    it 'sets the api_key, api_version, and env' do
      Monitorio.configure do |monitorio|
        monitorio.api_key = 'foo'
        monitorio.api_version = 'bar'
        monitorio.environment = 'baz'
      end

      expect(Monitorio.api_key).to eq('foo')
      expect(Monitorio.api_version).to eq('bar')
      expect(Monitorio.environment).to eq('baz')
    end
  end

  describe 'YAML configuration' do
    before(:all) do
      Monitorio.configure do |monitorio|
        monitorio.api_key = FAKE_API_KEY
      end
    end

    context '#read_config' do
      context 'when no config path is set' do
        it 'raises a configuration exception' do
          Monitorio.config = nil
          expect { Monitorio.read_config() }.to raise_error(Monitorio::ConfigurationError)
        end
      end

      context 'when a valid yaml file is supplied' do
        it 'returns a list of monitors' do
          data = Monitorio.read_config(SAMPLE_YAML_FILE)
          expect(data).to eq YAML.safe_load(File.read(Monitorio.config))
          expect(data.length == 3)
        end
      end

      context 'when an invalid yaml file is supplied' do
        it 'raises an exception' do
          expect { Monitorio.read_config(BAD_CONFIG_YAML_FILE) }.to raise_error(Monitorio::ConfigurationError)
          expect(Monitorio.config).to eq BAD_CONFIG_YAML_FILE
        end
      end

      context 'default YAML filename discovery' do
        after(:each) { Monitorio.config = nil }

        it 'prefers ./monitorio.yaml over ./cronitor.yaml when both exist' do
          Dir.mktmpdir('monitorio-yaml') do |dir|
            File.write(File.join(dir, 'monitorio.yaml'), "jobs:\n  from-monitorio:\n    schedule: '* * * * *'\n")
            File.write(File.join(dir, 'cronitor.yaml'), "jobs:\n  from-cronitor:\n    schedule: '* * * * *'\n")
            Dir.chdir(dir) do
              Monitorio.config = nil
              data = Monitorio.read_config
              expect(Monitorio.config).to eq('./monitorio.yaml')
              expect(data['jobs']).to have_key('from-monitorio')
            end
          end
        end

        it 'falls back to ./cronitor.yaml when ./monitorio.yaml does not exist' do
          Dir.mktmpdir('monitorio-yaml') do |dir|
            File.write(File.join(dir, 'cronitor.yaml'), "jobs:\n  from-cronitor:\n    schedule: '* * * * *'\n")
            Dir.chdir(dir) do
              Monitorio.config = nil
              data = Monitorio.read_config
              expect(Monitorio.config).to eq('./cronitor.yaml')
              expect(data['jobs']).to have_key('from-cronitor')
            end
          end
        end
      end
    end

    context '#apply_config' do
      context 'when no config path is set' do
        it 'raises a ConfigurationError' do
          Monitorio.config = nil
          expect{ Monitorio.apply_config() }.to raise_error(Monitorio::ConfigurationError)
        end
      end

      it 'makes a put request with a list of monitors and rollback: false' do
        data = Monitorio.read_config(SAMPLE_YAML_FILE)
        expect(Monitorio::Monitor).to receive(:put)
          .with(monitors: data, format: Monitorio::Monitor::Formats::YAML, rollback: false, timeout: 30)
          .and_return(data)

        Monitorio.apply_config()
      end
    end

    context '#validate_config' do
      context 'when no config path is set' do
        it 'raises a ConfigurationError' do
          Monitorio.config = nil
          expect{ Monitorio.validate_config() }.to raise_error(Monitorio::ConfigurationError)
        end
      end

      it 'makes a put request with a list of monitors and rollback: true' do
        data = Monitorio.read_config(SAMPLE_YAML_FILE)
        expect(Monitorio::Monitor).to receive(:put)
          .with(monitors: data, format: Monitorio::Monitor::Formats::YAML, rollback: true, timeout: 30)
          .and_return(data)
        Monitorio.validate_config()
      end
    end

    context '#generate_config' do
      let(:yaml_content) { "jobs:\n  test-job:\n    schedule: '* * * * *'\n" }
      let(:temp_config_path) { './spec/temp_monitorio.yaml' }
      let(:default_config_path) { './monitorio.yaml' }

      after(:each) do
        File.delete(temp_config_path) if File.exist?(temp_config_path)
        File.delete(default_config_path) if File.exist?(default_config_path)
        Monitorio.config = nil # Reset config to avoid test interference
      end

      context 'when no config path is set' do
        it 'uses default path ./monitorio.yaml' do
          Monitorio.config = nil
          expect(Monitorio::Monitor).to receive(:as_yaml).and_return(yaml_content)
          expect(File).to receive(:open).with('./monitorio.yaml', 'w').and_call_original

          # Mock the file write to avoid creating actual file
          allow(File).to receive(:open).with('./monitorio.yaml', 'w').and_yield(StringIO.new)

          result = Monitorio.generate_config
          expect(result).to be_nil
        end
      end

      context 'when config path is provided' do
        it 'uses the provided path' do
          expect(Monitorio::Monitor).to receive(:as_yaml).and_return(yaml_content)

          result = Monitorio.generate_config(temp_config_path)

          expect(result).to be_nil
          expect(File.exist?(temp_config_path)).to be(true)
          expect(File.read(temp_config_path)).to eq(yaml_content)
        end
      end

      context 'when Monitorio.config is set' do
        it 'uses Monitorio.config path' do
          Monitorio.config = temp_config_path
          expect(Monitorio::Monitor).to receive(:as_yaml).and_return(yaml_content)

          result = Monitorio.generate_config

          expect(result).to be_nil
          expect(File.exist?(temp_config_path)).to be(true)
          expect(File.read(temp_config_path)).to eq(yaml_content)
        end
      end
    end
  end

  describe '#job' do
    context 'when no errors are raise' do
      it 'pings run and complete states' do
        expect_any_instance_of(Monitorio::Monitor).to receive(:ping).with(hash_including(state: 'run')).and_return(true)
        expect_any_instance_of(Monitorio::Monitor).to receive(:ping).with(hash_including(state: 'complete')).and_return(true)

        Monitorio.job 'test-job' do
          puts("I am a test job")
        end
      end
    end

    context "when an error is raised" do
      it 'pings run and fail states' do
        expect_any_instance_of(Monitorio::Monitor).to receive(:ping).with(hash_including(state: 'run')).and_return(true)
        expect_any_instance_of(Monitorio::Monitor).to receive(:ping).with(hash_including(state: 'fail')).and_return(true)

        expect {
          Monitorio.job 'test-job' do
            raise StandardError.new("I am failing")
          end
        }.to raise_error(StandardError)
      end
    end
  end

  describe 'Telemetry API' do

    let(:monitor) { Monitorio::Monitor.new('test-key') }
    let(:valid_params) { {
      message: "hello there",
      metrics: {
          count: 1,
          error_count: 1,
          duration: 100,
      },
      env: "production",
      host: '10-0-0-223',
      series: 'world',
    } }

    ['run', 'complete', 'fail', 'ok'].each do |state|
      context "Ping #{state}" do
        before(:all) do
          Monitorio.configure do |monitorio|
            monitorio.api_key = FAKE_API_KEY
          end
        end

        after(:all) do
          Monitorio.api_key = nil
        end


        it "calls #{state} correctly" do
          expect(HTTParty).to receive(:get).and_return(instance_double(HTTParty::Response, code: 200))
          monitor.ping(state: state)
        end

        it "calls #{state} correctly with all params" do
          query = valid_params.clone
          query.merge({
            state: state,
            metric: ['count:1', 'error_count:1', 'duration:100']
          })
          query.delete(:metrics)

          expect(HTTParty).to receive(:get).with(
            monitor.send(:ping_api_url),
            hash_including({
              query: hash_including(query),
              headers: Monitorio::Monitor::Headers::JSON,
              timeout: 5,
            })
          ).and_return(instance_double(HTTParty::Response, code: 200))

          monitor.ping({state: state}.merge(valid_params))
        end
      end
    end

    context "when no api key is set" do
      it "logs an error to STDOUT" do
        Monitorio.api_key = nil
        expect(Monitorio.logger).to receive(:error)
        monitor.ping()
      end
    end

    context "when a custom ingest URL is set" do
      after { Monitorio.ingest_url = 'https://ingest.monitor.io' }

      it "uses the custom host in the ping request" do
        Monitorio.ingest_url = 'ping.com'
        Monitorio.api_key = FAKE_API_KEY
        expect(HTTParty).to receive(:get).with(
          "https://ping.com/p/#{FAKE_API_KEY}/test-key",
          hash_including({
            headers: Monitorio::Monitor::Headers::JSON,
            timeout: 5,
          })
        ).and_return(instance_double(HTTParty::Response, code: 200))
        monitor.ping()
      end
    end
  end

  describe 'Monitor' do
    before(:all) do
      Monitorio.configure do |monitorio|
        monitorio.api_key = FAKE_API_KEY
      end
    end

    context '#new' do
      it 'has the expected key' do
        expect(Monitorio::Monitor.new('test-key').key).to eq 'test-key'
      end
    end

    context '#put' do
      it 'should create a monitor' do
        expect(HTTParty).to receive(:put).and_return(
          instance_double(HTTParty::Response, code: 200, body: {'monitors': [MONITOR]}.to_json)
        )
        monitor = Monitorio::Monitor.put(key: 'test-job', schedule: '* * * * *', type: 'job')
      end

      it 'should create a set of monitors' do
        expect(HTTParty).to receive(:put).and_return(
          instance_double(HTTParty::Response, code: 200, body: {'monitors': [MONITOR, MONITOR_2]}.to_json)
        )
        monitor = Monitorio::Monitor.put(monitors: [MONITOR, MONITOR_2])
      end

      context 'api validation fails' do
        it 'should return a Monitorio:Error on API validation error ' do
        end
      end
    end

    context '#as_yaml' do
      let(:yaml_response) { "jobs:\n  test-job:\n    schedule: '* * * * *'\n" }

      it 'should fetch YAML configuration from API' do
        expect(HTTParty).to receive(:get).with(
          'https://monitor.io/api/monitors.yaml',
          hash_including(
            basic_auth: { username: FAKE_API_KEY, password: '' },
            headers: hash_including('Content-Type': 'application/yaml'),
            timeout: 10
          )
        ).and_return(instance_double(HTTParty::Response, code: 200, body: yaml_response))

        result = Monitorio::Monitor.as_yaml
        expect(result).to eq(yaml_response)
      end

      it 'should use custom API key when provided' do
        custom_api_key = 'custom_key'
        expect(HTTParty).to receive(:get).with(
          'https://monitor.io/api/monitors.yaml',
          hash_including(
            basic_auth: { username: custom_api_key, password: '' }
          )
        ).and_return(instance_double(HTTParty::Response, code: 200, body: yaml_response))

        Monitorio::Monitor.as_yaml(api_key: custom_api_key)
      end

      it 'should use custom API version when provided' do
        api_version = '2023-01-01'
        expect(HTTParty).to receive(:get).with(
          'https://monitor.io/api/monitors.yaml',
          hash_including(
            headers: hash_including(:'Cronitor-Version' => api_version)
          )
        ).and_return(instance_double(HTTParty::Response, code: 200, body: yaml_response))

        Monitorio::Monitor.as_yaml(api_version: api_version)
      end

      context 'when no API key is available' do
        it 'raises an error' do
          original_api_key = Monitorio.api_key
          Monitorio.api_key = nil

          expect { Monitorio::Monitor.as_yaml }.to raise_error(Monitorio::Error, /No API key detected/)

          Monitorio.api_key = original_api_key
        end
      end

      context 'when API returns an error' do
        it 'raises an error with the response details' do
          expect(HTTParty).to receive(:get).and_return(
            instance_double(HTTParty::Response, code: 400, body: 'Bad Request')
          )

          expect { Monitorio::Monitor.as_yaml }.to raise_error(Monitorio::Error, /Unexpected error 400: Bad Request/)
        end
      end
    end

    context '#data' do
      it 'should fetch the monitor with monitorio api key' do
        expect(HTTParty).to receive(:get).with("https://monitor.io/api/monitors", hash_including(basic_auth: {username: Monitorio.api_key, password: ''})).and_return(
          instance_double(HTTParty::Response, code: 200, body: MONITOR.to_json)
        )
        Monitorio::Monitor.new('test-job').data
      end

      context 'when monitor api key is provided' do
        it 'should fetch the monitor with monitor api key' do
          api_key = 'monitor_api_key'
          expect(HTTParty).to receive(:get).with("https://monitor.io/api/monitors", hash_including(basic_auth: {username: api_key, password: ''})).and_return(
            instance_double(HTTParty::Response, code: 200, body: MONITOR.to_json)
          )
          Monitorio::Monitor.new('test-job', api_key: api_key).data
        end
      end
    end
  end

  describe 'functional tests - ', type: 'functional' do
    before(:all) do
      Monitorio.configure do |monitorio|
        monitorio.api_key = ENV['MONITORIO_API_KEY'] || ENV['CRONITOR_API_KEY']
        monitorio.config = SAMPLE_YAML_FILE
      end
    end

    it 'Creates a monitor' do
      monitor = Monitorio::Monitor.put(key: 'test-key', schedule: '*/5 * * * *', type: 'job')
      expect(monitor.data[:key]).to eq('test-key')
    end

    it 'Syncs yaml config' do
      Monitorio.apply_config
    end

    it 'Pings a monitor' do
      monitor = Monitorio::Monitor.new('ruby-test-pings')
      monitor.ping
      monitor.ping(state: 'run')
      monitor.ping(state: 'complete', metrics: {duration: 100, error_count:10}, host:'uranus1', message: 'holla')
    end

    it 'Pauses a monitor' do
      monitor = Monitorio::Monitor.new('test-key')
      monitor.pause
      monitor.unpause
    end

    it 'Deletes a monitor' do
      monitor = Monitorio::Monitor.new('test-key')
      expect(monitor.delete).to be(true)
    end

  end
end

