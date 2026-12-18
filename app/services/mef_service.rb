# TODO: implement .with_lock or equivalent to prevent too many connections with mef (?)
class MefService
  V16 = "8c46c9dccfc4da4b0acec5813966b1ba68abe245".freeze
  V17 = "01120f1924dcbd7b023b14dcf6067b82af97060d".freeze
  LIVE_VERSIONS = [V16, V17].freeze
  MEF_TIME_ZONE = "America/New_York"

  # The GYR efiler Java app is not baked into the container image. Each version's classes
  # and config zips are downloaded the first time they are needed from the bucket named by
  # GYR_EFILER_RELEASES_BUCKET, which lives in this environment's own AWS account. Access
  # is through the task role (or, locally, whatever AWS_PROFILE points at); there are no
  # static release credentials.
  RELEASES_REGION = "us-east-1"
  DOWNLOAD_LOCK = Mutex.new

  # SHA-256 of every release zip we run, per version. The zips are executable code, so a
  # download is only kept if it matches. When adding a version (see the release steps in
  # the update-IRS-SDK doc), run `bundle exec ruby script/download_gyr_efiler.rb` and copy
  # the checksums it prints here. A version with no entry is refused.
  RELEASE_SHA256 = {
    V16 => {"classes" => nil, "config" => nil},
    V17 => {"classes" => nil, "config" => nil}
  }.freeze

  RETRYABLE_LOG_CONTENTS = [
    /Transaction Result: The server sent HTTP status code 302: Moved Temporarily/,
    /connect timed out - Fault Code: soap:Server/,
    /Transaction Result: The server sent HTTP status code 401: Unauthorized/,
    /Transaction Result: The server sent HTTP status code 403: Forbidden/,
    /SSLException:Unsupported or unrecognized SSL message/,
    /Transaction Result: Fault String: Session limit reached/,
    /The server sent HTTP status code 503: Service Unavailable/,
    /Failed to parse XML document/,
    /Cookie validation for session/,
    /The server sent HTTP status code 500: Internal Server Error/,
    /HTTP transport error: java.net.ConnectException/,
    /HTTP transport error: javax.net.ssl.SSLException/
  ]

  # The MeF SDK's audit log records the ETIN, ASID, login certificate and SAML session
  # tokens in cleartext, alongside the submission itself, and offers no way to turn that
  # off. Its contents reach an exception message, which is logged and relayed to the
  # client, so reduce it to the fields that explain a failure. Allowlisted rather than
  # denylisted: a field a future SDK version adds is then redacted by default.
  #
  # Append-only: adding a field is the only change that widens what reaches the logs and the
  # client, and never removing keeps one list correct across the two gyr-efiler versions demo
  # and production run during ATS testing. `bin/rails mef:audit_log_labels` shows what the
  # pinned build writes and how each field is treated.
  AUDIT_LOG_ALLOWED_FIELDS = [
    "Name of Service Call",
    "Transaction Submission Date/Time",
    "Transaction IRS Response Date/Time",
    "Transaction Result",
    "Toolkit Version",
    "IssueInstant"
  ]

  def self.get_mef_credentials(api_client_name)
    aws_client = Aws::SecretsManager::Client.new
    environment = Rails.env.production? ? "production" : "demo"
    response = aws_client.get_secret_value(secret_id: "efiler-api/#{environment}/efiler-api-client-credentials/#{api_client_name}")
    JSON.parse(response.secret_string).transform_keys { |k| k.to_sym }
  end

  def self.run_efiler_command(mef_credentials, *args)
    Dir.mktmpdir do |working_directory|
      FileUtils.mkdir_p(File.join(working_directory, "output", "log"))
      config_dir = create_config_dir(working_directory, mef_credentials)
      classes_zip_path = ensure_gyr_efiler_downloaded(mef_credentials[:mef_env])

      # /Library/Java/JavaVirtualMachines
      java = ENV["VITA_MIN_JAVA_HOME"] ? File.join(ENV["VITA_MIN_JAVA_HOME"], "bin", "java") : "java"

      argv = [java, "-cp", classes_zip_path, "org.codeforamerica.gyr.efiler.App", config_dir, mef_credentials[:mef_env], *args]
      r, w = IO.pipe
      pid = Process.spawn(*argv,
        unsetenv_others: true,
        chdir: working_directory,
        in: "/dev/null",
        out: w,
        err: [:child, :out])
      w.close
      Process.wait(pid)
      # Drain the pipe so the child can exit, but do not relay the Java output: it is
      # unstructured, so it cannot be allowlisted the way the audit log can.
      r.read
      r.close
      raise StandardError.new("Process failed to exit?") unless $?.exited?

      exit_code = $?.exitstatus
      if exit_code != 0
        log_contents = File.read(File.join(working_directory, "audit_log.txt"))
        # Classify against the raw log and raise with the redacted copy, so redaction
        # cannot change which failures are treated as retryable.
        if log_contents.split("\n").include?("Transaction Result: java.net.SocketTimeoutException: Read timed out")
          raise RetryableError, redact_audit_log(log_contents)
        elsif RETRYABLE_LOG_CONTENTS.any? { |contents| log_contents.match(contents) }
          raise RetryableError, redact_audit_log(log_contents)
        else
          raise StandardError, "Non-Retryable Mef Error\nMeF SDK log:\n#{redact_audit_log(log_contents)}"
        end
      end

      get_single_file_from_zip(Dir.glob(File.join(working_directory, "output", "*.zip"))[0])
    end
  end

  private_class_method def self.version_for(mef_env)
    if mef_env == "prod" && Time.find_zone!(MEF_TIME_ZONE).today.year < 2027
      V16
    else
      V17
    end
  end

  # A field runs from its label to the start of the next one, so a value spanning many lines —
  # certificates and request bodies both do — is one chunk, kept or dropped whole. Text before
  # the first label, and any label not named above, is dropped. Redacted fields keep a
  # placeholder so the shape of the failure is still legible.
  private_class_method def self.redact_audit_log(contents)
    label_pattern = /[A-Za-z][A-Za-z0-9 \/]*:/
    fields = contents.to_s.split(/(?=^#{label_pattern})/)

    redacted = fields.filter_map do |field|
      label = field[/\A#{label_pattern}/]&.delete_suffix(":")
      next if label.nil?

      if AUDIT_LOG_ALLOWED_FIELDS.include?(label)
        field.rstrip
      else
        "#{label}: [REDACTED]"
      end
    end

    redacted.join("\n")
  end

  private_class_method def self.create_config_dir(working_directory, mef_credentials)
    mef_credentials => {app_sys_id:, etin:, cert_base64:, mef_env:}

    config_dir = File.join(working_directory, "gyr_efiler_config")
    FileUtils.mkdir(config_dir)

    config_zip_path = ensure_gyr_efiler_file("config", version_for(mef_env))

    unzip_command = "unzip -o #{config_zip_path} -d #{working_directory}"
    Open3.popen3(unzip_command) do |_, _, stderr, wait_thr|
      if wait_thr.value.exitstatus != 0
        abort("Command #{unzip_command} failed with #{stderr.read.chomp}")
      end
    end

    write_mef_credentials_to_config_dir(app_sys_id, cert_base64, etin, config_dir)

    config_dir
  end

  private_class_method def self.write_mef_credentials_to_config_dir(app_sys_id, efile_cert_base64, etin, config_dir)
    properties_content = <<~PROPERTIES
      etin=#{etin}
      app_sys_id=#{app_sys_id}
    PROPERTIES
    File.write(File.join(config_dir, "gyr_secrets.properties"), properties_content)
    File.write(File.join(config_dir, "secret_key_and_cert.p12.key"), Base64.decode64(efile_cert_base64), mode: "wb")
  end

  private_class_method def self.ensure_gyr_efiler_downloaded(mef_env)
    ensure_gyr_efiler_file("classes", version_for(mef_env))
  end

  # Returns the path to a release zip, downloading it from S3 if it is not on disk yet.
  # A download is verified against RELEASE_SHA256 before it is moved into place, so a zip
  # that does not match is never left where the app would run it. Pass verify: false only
  # to fetch a new release in order to pin its checksum (script/download_gyr_efiler.rb).
  def self.ensure_gyr_efiler_file(kind, version, verify: true)
    path = File.join(Dir.pwd, "gyr_efiler", "gyr-efiler-#{kind}-#{version}.zip")
    return path if File.exist?(path)

    expected_sha256 = RELEASE_SHA256.dig(version, kind) if verify
    if verify && expected_sha256.blank?
      raise ReleaseChecksumError, "No SHA-256 is pinned for gyr-efiler #{kind} #{version}; add it to MefService::RELEASE_SHA256"
    end

    DOWNLOAD_LOCK.synchronize do
      return path if File.exist?(path)

      FileUtils.mkdir_p(File.dirname(path))
      # Download to a temporary name and rename, so a reader never sees a partial file.
      partial_path = "#{path}.#{Process.pid}.partial"
      begin
        releases_client.get_object(
          response_target: partial_path,
          bucket: releases_bucket,
          key: File.basename(path)
        )
        if verify
          actual_sha256 = Digest::SHA256.file(partial_path).hexdigest
          unless ActiveSupport::SecurityUtils.secure_compare(actual_sha256, expected_sha256)
            raise ReleaseChecksumError, "gyr-efiler #{kind} #{version} does not match its pinned SHA-256 (got #{actual_sha256})"
          end
        end
        File.rename(partial_path, path)
      ensure
        FileUtils.rm_f(partial_path)
      end
    end

    path
  end

  # Downloads every live release without verifying it and returns each zip's SHA-256, for
  # `script/download_gyr_efiler.rb`, which prints them so a new release can be pinned.
  def self.download_gyr_efiler
    LIVE_VERSIONS.flat_map do |version|
      %w[classes config].map do |kind|
        path = ensure_gyr_efiler_file(kind, version, verify: false)
        [File.basename(path), Digest::SHA256.file(path).hexdigest]
      end
    end.to_h
  end

  private_class_method def self.releases_bucket
    ENV.fetch("GYR_EFILER_RELEASES_BUCKET") do
      raise "GYR_EFILER_RELEASES_BUCKET is not set; it names the bucket holding the GYR efiler release zips"
    end
  end

  private_class_method def self.releases_client
    Aws::S3::Client.new(region: RELEASES_REGION)
  end

  private_class_method def self.get_single_file_from_zip(zipfile_path)
    Zip::File.open(zipfile_path) do |zipfile|
      entries = zipfile.entries
      raise StandardError.new("Zip file contains more than 1 file") if entries.size != 1

      return zipfile.read(entries.first.name)
    end
  end

  private_class_method def self.system!(*args)
    system(*args) || abort("\n== Command #{args} failed ==")
  end

  class RetryableError < StandardError; end
  class ReleaseChecksumError < StandardError; end
end
