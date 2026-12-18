require "rails_helper"

describe MefService do
  let(:mef_credentials) { {mef_env: "test", app_sys_id: "foo", etin: "bar", cert_base64: "baz"} }

  before do
    allow(described_class).to receive(:create_config_dir)
    allow(described_class).to receive(:ensure_gyr_efiler_downloaded).and_return("/tmp/hypothetical_classes.zip")
  end

  describe "#get_api_client_mef_credentials" do
    let(:mock_secrets_manager_client) { instance_double(Aws::SecretsManager::Client) }
    let(:client_app_name) { "ClientAppName" }
    before do
      allow(Aws::SecretsManager::Client).to receive(:new).and_return(mock_secrets_manager_client)
      allow(mock_secrets_manager_client).to receive(:get_secret_value)
    end

    it "gets the credentials corresponding to the client app name in the jwt and converts keys to symbols" do
      secrets_hash = {"mef_env" => "test", "app_sys_id" => "foo", "etin" => "bar", "cert_base64" => "baz"}
      allow(mock_secrets_manager_client)
        .to receive(:get_secret_value)
        .with(secret_id: "efiler-api/demo/efiler-api-client-credentials/#{client_app_name}")
        .and_return(Aws::SecretsManager::Types::GetSecretValueResponse.new(secret_string: secrets_hash.to_json))

      expect(described_class.get_mef_credentials(client_app_name))
        .to eq({mef_env: "test", app_sys_id: "foo", etin: "bar", cert_base64: "baz"})
    end
  end

  describe ".ensure_gyr_efiler_file" do
    let(:s3_client) { instance_double(Aws::S3::Client) }
    let(:version) { MefService::V17 }
    let(:filename) { "gyr-efiler-classes-#{version}.zip" }
    let(:contents) { "zip contents" }
    let(:sha256) { Digest::SHA256.hexdigest(contents) }

    around do |example|
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) { example.run }
      end
    end

    before do
      stub_const("MefService::RELEASE_SHA256", {version => {"classes" => sha256, "config" => sha256}})
      allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
      allow(s3_client).to receive(:get_object) { |response_target:, **| File.write(response_target, contents) }
    end

    around do |example|
      ClimateControl.modify(GYR_EFILER_RELEASES_BUCKET: "efiler-api-demo-gyr-efiler-releases") { example.run }
    end

    it "downloads a missing zip from the configured bucket and returns its path" do
      path = described_class.ensure_gyr_efiler_file("classes", version)

      expect(s3_client).to have_received(:get_object)
        .with(hash_including(bucket: "efiler-api-demo-gyr-efiler-releases", key: filename))
      expect(File.read(path)).to eq(contents)
      expect(path).to end_with("gyr_efiler/#{filename}")
      expect(Dir.glob("gyr_efiler/*.partial")).to be_empty
    end

    it "uses the default AWS credential chain" do
      described_class.ensure_gyr_efiler_file("classes", version)

      expect(Aws::S3::Client).to have_received(:new).with(region: "us-east-1")
    end

    it "does not download a zip that is already on disk" do
      FileUtils.mkdir_p("gyr_efiler")
      File.write("gyr_efiler/#{filename}", "existing")

      described_class.ensure_gyr_efiler_file("classes", version)

      expect(s3_client).not_to have_received(:get_object)
    end

    it "refuses a download that does not match the pinned checksum, and keeps nothing" do
      allow(s3_client).to receive(:get_object) { |response_target:, **| File.write(response_target, "tampered") }

      expect { described_class.ensure_gyr_efiler_file("classes", version) }
        .to raise_error(MefService::ReleaseChecksumError, /does not match/)
      expect(Dir.glob("gyr_efiler/*")).to be_empty
    end

    it "refuses a version that has no pinned checksum, without downloading" do
      stub_const("MefService::RELEASE_SHA256", {version => {"classes" => nil}})

      expect { described_class.ensure_gyr_efiler_file("classes", version) }
        .to raise_error(MefService::ReleaseChecksumError, /No SHA-256 is pinned/)
      expect(s3_client).not_to have_received(:get_object)
    end

    it "skips verification only when asked to, to pin a new release" do
      stub_const("MefService::RELEASE_SHA256", {})

      path = described_class.ensure_gyr_efiler_file("classes", version, verify: false)

      expect(File.read(path)).to eq(contents)
    end

    it "leaves no partial file behind when the download fails" do
      allow(s3_client).to receive(:get_object) do |response_target:, **|
        File.write(response_target, "partial")
        raise Aws::S3::Errors::AccessDenied.new(nil, "denied")
      end

      expect { described_class.ensure_gyr_efiler_file("classes", version) }
        .to raise_error(Aws::S3::Errors::AccessDenied)
      expect(Dir.glob("gyr_efiler/*")).to be_empty
    end

    it "fails clearly when the bucket is not configured" do
      ClimateControl.modify(GYR_EFILER_RELEASES_BUCKET: nil) do
        expect { described_class.ensure_gyr_efiler_file("classes", version) }
          .to raise_error(/GYR_EFILER_RELEASES_BUCKET is not set/)
      end
    end
  end

  describe ".download_gyr_efiler" do
    let(:s3_client) { instance_double(Aws::S3::Client) }

    around do |example|
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          ClimateControl.modify(GYR_EFILER_RELEASES_BUCKET: "bucket") { example.run }
        end
      end
    end

    it "downloads every live release and returns each zip's SHA-256" do
      allow(Aws::S3::Client).to receive(:new).and_return(s3_client)
      allow(s3_client).to receive(:get_object) { |response_target:, **| File.write(response_target, "zip") }

      checksums = described_class.download_gyr_efiler

      expect(checksums.keys).to include("gyr-efiler-classes-#{MefService::V16}.zip", "gyr-efiler-config-#{MefService::V17}.zip")
      expect(checksums.size).to eq(4)
      expect(checksums.values.uniq).to eq([Digest::SHA256.hexdigest("zip")])
    end
  end

  describe ".version_for" do
    include ActiveSupport::Testing::TimeHelpers

    let(:eastern) { Time.find_zone!(MefService::MEF_TIME_ZONE) }

    context "for production" do
      it "uses V16 through the end of 2026 Eastern, even once it is 2027 in UTC" do
        travel_to(eastern.local(2026, 12, 31, 23, 59)) do
          expect(described_class.send(:version_for, "prod")).to eq(MefService::V16)
        end
      end

      it "uses V17 from the start of 2027 Eastern" do
        travel_to(eastern.local(2027, 1, 1, 0, 0)) do
          expect(described_class.send(:version_for, "prod")).to eq(MefService::V17)
        end
      end
    end

    context "for ATS" do
      it "uses V17 before 2027" do
        travel_to(eastern.local(2026, 10, 14)) do
          expect(described_class.send(:version_for, "test")).to eq(MefService::V17)
        end
      end
    end
  end

  describe ".run_efiler_command" do
    context "success" do
      let(:zip_data) do
        buf = Zip::OutputStream.write_buffer do |zio|
          zio.put_next_entry("filename.txt")
          zio.write "File contents"
        end
        buf.seek(0)
        buf.string
      end

      before do
        allow(Process).to receive(:spawn) do |_argv, chdir:, unsetenv_others:, in:, out:, err:|
          File.binwrite("#{chdir}/output/gyr-efiler-output.zip", zip_data)

          `true` # Run a successful command so that $? is set

          0 # Return a hypothetical process ID
        end

        allow(Process).to receive(:wait)
      end

      it "returns the file contents" do
        expect(described_class.run_efiler_command(mef_credentials)).to eq("File contents")
      end
    end

    context "command failure" do
      before do
        allow(Process).to receive(:spawn) do |_argv, chdir:, unsetenv_others:, in:, out:, err:|
          File.binwrite("#{chdir}/audit_log.txt", log_output)

          `false` # Run a command so that $? is set

          0 # Return a hypothetical process ID
        end

        allow(Process).to receive(:wait)
      end

      context "for unknown errors" do
        let(:log_output) { "Earlier line\nLogin Certificate: blahBlahBlah\nLog output" }
        let(:stdout_output) { "Java exception: blew up at line 42" }

        before do
          allow(Process).to receive(:spawn) do |_argv, chdir:, unsetenv_others:, in:, out:, err:|
            File.binwrite("#{chdir}/audit_log.txt", log_output)
            out.write(stdout_output)

            `false`
            0
          end
        end

        it "raises an exception with the redacted log, and without the Java output" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(StandardError, "Non-Retryable Mef Error\nMeF SDK log:\nLogin Certificate: [REDACTED]")
        end
      end

      context "when the audit log carries credentials and taxpayer data" do
        let(:log_output) do
          <<~LOG
            Name of Service Call: Login
            Message ID of Service Call: abcdefg
            ETIN of Service Call: 1234
            ASID: 121212
            Login Certificate: abc123
            abc123continuationline
            SAML SMSESSION Attribute Value: abc123
            Request data: <?xml version="1.0"?>
            <Submission>taxpayer name and tin</Submission>
            Unrecognised Future Field: whatever the SDK adds next
            Transaction Result: The server sent HTTP status code 418: I am a teapot
          LOG
        end

        # Multi-line values (the certificate, the request body) are suppressed along with
        # the field that opened them, and an unrecognised label is redacted rather than
        # passed through.
        let(:expected_message) do
          <<~MESSAGE.chomp
            Non-Retryable Mef Error
            MeF SDK log:
            Name of Service Call: Login
            Message ID of Service Call: [REDACTED]
            ETIN of Service Call: [REDACTED]
            ASID: [REDACTED]
            Login Certificate: [REDACTED]
            SAML SMSESSION Attribute Value: [REDACTED]
            Request data: [REDACTED]
            Unrecognised Future Field: [REDACTED]
            Transaction Result: The server sent HTTP status code 418: I am a teapot
          MESSAGE
        end

        it "keeps only the fields that explain the failure" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(StandardError, expected_message)
        end
      end

      context "when the cause is a gyr-efiler socket timeout" do
        let(:log_output) { "Earlier line\nLogin Certificate: blahBlahBlah\nTransaction Result: java.net.SocketTimeoutException: Read timed out\nLog output" }

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when the cause is a gyr-efiler login moved temporarily" do
        let(:log_output) do
          <<~AUDIT_LOG
            Name of Service Call: Login
            Message ID of Service Call: abcdefg
            Transaction Submission Date/Time: 2021-09-11T11:58:02Z
            ETIN of Service Call: 1234
            ASID: 121212
            Toolkit Version: 2020v11.1
            Request data: N/A
            Name of Service Call: Login
            Message ID of Service Call: abcdefg
            Transaction Result: The server sent HTTP status code 302: Moved Temporarily
          AUDIT_LOG
        end

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when there was a SOAP connect time out" do
        let(:log_output) do
          <<~AUDIT_LOG
            Name of Service Call: Login
            Message ID of Service Call: abcdefg
            Transaction Submission Date/Time: 2021-09-20T22:33:26Z
            ETIN of Service Call: 1234
            ASID: 121212
            Login Certificate: abc123
            Toolkit Version: 2020v11.1
            Request data: N/A
            Name of Service Call: Login
            Message ID of Service Call: abcdefg
            Transaction IRS Response Date/Time:
            Transaction Result: Fault String: Error while sending a request to http://MeF-A2A-Remote/a2a/mef/Login : connect timed out - Fault Code: soap:Server - Detail: <?xml version="1.0" encoding="UTF-8"?>__
          AUDIT_LOG
        end

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when 'unauthorized' for efile" do
        let(:log_output) { "Earlier line\nLogin Certificate: blahBlahBlah\nTransaction Result: The server sent HTTP status code 401: Unauthorized\nLog output" }

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when 'forbidden' for efile" do
        let(:log_output) { "Earlier line\nLogin Certificate: blahBlahBlah\nTransaction Result: The server sent HTTP status code 403: Forbidden\nLog output" }

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when failed to parse XML" do
        let(:log_output) { "Transaction Result: Fault String: IDP Rule 'MeF Process Error IDP Rule' aborted processing.__Failed to parse XML document: Characters larger than 4 bytes are not supported: byte 0x8b implies a length of more than 4 bytes - Fault Code: soap:Client - Detail: <?xml version=\"1.0\" encoding=\"UTF-8\"?>" }

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when session token invalid" do
        let(:log_output) { "Transaction Result: Fault String: IDP Rule 'MeF Process Error IDP Rule' aborted processing.__Cookie validation for session 'IkH...g==' failed because 'Invalid session token' - Fault Code: soap:Client - Detail: <?xml version=\"1.0\" encoding=\"UTF-8\"?>__" }

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when there was an Internal Server Error" do
        let(:log_output) do
          <<~LOG
            Name of Service Call: Login
            Message ID of Service Call: REDACTED
            Transaction Result: The server sent HTTP status code 500: Internal Server Error
          LOG
        end

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when javax.net.ssl.SSLException" do
        let(:log_output) do
          <<~LOG
            Name of Service Call: Login
            Message ID of Service Call: REDACTED
            Transaction Result: HTTP transport error: javax.net.ssl.SSLException: Received fatal alert: internal_error>
          LOG
        end

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end

      context "when java.net.ConnectException" do
        let(:log_output) do
          <<~LOG
            Name of Service Call: Login
            Message ID of Service Call: REDACTED
            Transaction Result: HTTP transport error: java.net.ConnectException: Connection refused (Connection refused)>
          LOG
        end

        it "raises a RetryableError" do
          expect {
            described_class.run_efiler_command(mef_credentials)
          }.to raise_error(MefService::RetryableError)
        end
      end
    end
  end
end
