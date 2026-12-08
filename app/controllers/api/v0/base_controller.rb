class Api::V0::BaseController < ApplicationController
  JWT_AUDIENCE = "efiler-api"
  JWT_CLOCK_SKEW_SECONDS = 30
  JWT_MAX_LIFETIME_SECONDS = 300

  before_action :generate_api_request_id
  before_action :verify_client_name_and_signature

  rescue_from ActionController::ParameterMissing, with: :showable_error
  rescue_from Aws::SecretsManager::Errors::ServiceError, with: :aws_error
  rescue_from JWT::DecodeError, with: :jwt_error

  # A random API Request ID is returned to the client synchronously and also included in all webhook requests.
  # This is so that the client can correspond a webhook callback to the originating API request.
  # This pattern requires that clients persist records of all API calls that so that they can look them up by request ID
  # upon receiving a webhook callback and take appropriate steps to resolve whatever action initiated the API request.
  attr_reader :api_request_id
  def generate_api_request_id
    @api_request_id = SecureRandom.uuid
  end

  def showable_error(exception)
    Rails.logger.error("Encountered showable error: #{loggable_exception(exception)}")
    render json: exception.message, status: :bad_request
  end

  def aws_error(exception)
    Rails.logger.error("Encountered error while contacting AWS: #{loggable_exception(exception)}")
    head :unauthorized
  end

  def jwt_error(exception)
    Rails.logger.error("Encountered JWT verification error: #{loggable_exception(exception)}")
    head :unauthorized
  end

  # Exception messages here can embed submitted/IRS data, so production logs the class alone;
  # non-production logs the full exception for debugging.
  def loggable_exception(exception)
    Rails.env.production? ? exception.class : exception
  end

  def verify_client_name_and_signature
    authorization_header = request.headers["HTTP_AUTHORIZATION"]
    token = JWT::EncodedToken.new(authorization_header.delete_prefix("Bearer "))

    client_credentials = MefService.get_mef_credentials(api_client_name)
    client_public_key_base64 = client_credentials[:efiler_api_public_key]
    client_public_key = OpenSSL::PKey::RSA.new(Base64.decode64(client_public_key_base64))
    token.verify_signature!(algorithm: "RS256", key: client_public_key)
    token.verify_claims!(
      required: %w[aud iat exp],
      aud: JWT_AUDIENCE,
      iat: {leeway: JWT_CLOCK_SKEW_SECONDS},
      exp: {leeway: JWT_CLOCK_SKEW_SECONDS}
    )
    verify_token_lifetime!(token.payload)
  end

  def verify_token_lifetime!(claims)
    lifetime = claims["exp"] - claims["iat"]
    return if lifetime <= JWT_MAX_LIFETIME_SECONDS

    raise JWT::InvalidPayload, "Token lifetime exceeds #{JWT_MAX_LIFETIME_SECONDS} seconds"
  end

  def api_client_name
    authorization_header = request.headers["HTTP_AUTHORIZATION"]
    token = JWT::EncodedToken.new(authorization_header.delete_prefix("Bearer "))
    token.unverified_payload["iss"]
  end
end
