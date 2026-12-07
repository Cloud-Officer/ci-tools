# frozen_string_literal: true

module Deploy
  module Cloudfront
    private

    def find_matching_distribution(cloudfront, environment)
      matches =
        cloudfront.list_distributions.flat_map do |page|
          page.distribution_list.items.select do |distribution|
            distribution.aliases.items.any? { |a| a == environment || a.start_with?("#{environment}.") }
          end
        end

      raise("Multiple cloudfront distributions match environment '#{environment}': #{matches.map(&:id).join(', ')}") if matches.length > 1

      matches.first
    end

    def viewer_request_association(associations)
      Array(associations.items).find { |item| item.event_type == 'viewer-request' }
    end

    def update_distribution_lambda(cloudfront, distribution, function_arn)
      current = viewer_request_association(distribution.default_cache_behavior.lambda_function_associations)
      return if current&.lambda_function_arn == function_arn

      log("Updating distribution #{distribution.id} lambda function associations to #{function_arn}...")
      config = cloudfront.get_distribution_config({ id: distribution.id })
      config_assoc = config.distribution_config.default_cache_behavior.lambda_function_associations
      target = viewer_request_association(config_assoc)

      if target
        target.lambda_function_arn = function_arn
      else
        config_assoc.items.push({ event_type: 'viewer-request', include_body: false, lambda_function_arn: function_arn })
        config_assoc.quantity += 1
      end

      cloudfront.update_distribution({ id: distribution.id, if_match: config.etag, distribution_config: config.distribution_config })
      log("Update completed successfully for distribution #{distribution.id} and lambda function associations to #{function_arn}.")
    end

    def publish_lambda_and_update_cloudfront(options)
      log("Publishing lambda version for function #{options[:lambda_publish_version]}...")
      lambda_client = Aws::Lambda::Client.new
      version = lambda_client.publish_version({ function_name: "#{options[:environment]}-#{options[:lambda_publish_version]}" })
      log("Publish completed successfully for function ARN = #{version.function_arn}.")
      log('Checking cloudfront distributions...')
      cloudfront = Aws::CloudFront::Client.new
      distribution = find_matching_distribution(cloudfront, options[:environment])
      raise('Unable to find cloudfront distribution') if distribution.nil?

      update_distribution_lambda(cloudfront, distribution, version.function_arn)
    end
  end
end
