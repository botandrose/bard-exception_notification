# frozen_string_literal: true

RSpec.describe Bard::ExceptionNotification do
  describe "web requests" do
    it "emails the exception with the app's name in the subject" do
      request "/boom"

      expect(deliveries.size).to eq 1
      mail = deliveries.first
      expect(mail.subject).to eq %([dummy] boom#show (RuntimeError) "boom")
      expect(mail.to).to eq ["micah@botandrose.com"]
      expect(mail.from).to eq ["errors@bardtracker.com"]
    end

    it "keeps cookies, credentials and the session out of the email" do
      _status, headers, _body = Rails.application.call(Rack::MockRequest.env_for("/login", "HTTP_HOST" => "dummy.test"))
      session_cookie = headers["set-cookie"][/\A[^;]+/]

      request "/boom", "HTTP_COOKIE" => session_cookie, "HTTP_AUTHORIZATION" => "Bearer sekritbearertoken"

      body = deliveries.first.body.to_s
      expect(body).not_to include "sekrit", session_cookie.split("=").last
      expect(body).to match(/HTTP_COOKIE\s*: \[FILTERED\]/)
      expect(body).to match(/rack\.request\.cookie_hash\s*: \[FILTERED\]/)
      expect(body).to match(/rack\.request\.cookie_string\s*: \[FILTERED\]/)
      expect(body).to match(/action_dispatch\.request\.unsigned_session_cookie\s*: \[FILTERED\]/)
      expect(body).not_to match(/^Session:$/)
    end

    it "keeps secret_key_base and the cookie salts out of the email" do
      request "/boom"

      body = deliveries.first.body.to_s
      expect(body).not_to include Rails.application.secret_key_base
      expect(body).to match(/action_dispatch\.secret_key_base\s*: \[FILTERED\]/)
      expect(body).to match(/action_dispatch\.signed_cookie_salt\s*: \[FILTERED\]/)
      expect(body).to match(/action_dispatch\.authenticated_encrypted_cookie_salt\s*: \[FILTERED\]/)
    end

    it "keeps a posted form's raw fields out of the email" do
      request "/boom", method: "POST", params: { "password" => "sekritpassword", "user[password]" => "sekritnested" }

      body = deliveries.first.body.to_s
      expect(body).not_to include "sekrit"
      expect(body).to match(/rack\.request\.form_pairs\s*: \[FILTERED\]/)
    end

    it "keeps Rack's parse error, which quotes a malformed form's raw value, out of the environment section" do
      request "/rack_boom", method: "POST", input: "password=sekrit%zz", "CONTENT_TYPE" => "application/x-www-form-urlencoded"

      environment = deliveries.first.body.to_s[/^Environment:.*/m]
      expect(environment).not_to include "sekrit"
      expect(environment).to match(/rack\.request\.form_error\s*: \[FILTERED\]/)
    end

    it "filters the data section through the app's filter_parameters" do
      env = Rack::MockRequest.env_for("/boom", "HTTP_HOST" => "dummy.test")
      ExceptionNotifier.notify_exception(RuntimeError.new("boom"), env:, data: { password: "sekritpassword", note: "visible" })

      body = deliveries.first.body.to_s
      expect(body).not_to include "sekritpassword"
      expect(body).to include "visible"
    end

    it "sends nothing outside production" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("staging"))

      request "/boom"

      expect(deliveries).to be_empty
    end

    it "ignores requests with invalid UTF-8" do
      request "/bad_utf8"

      expect(deliveries).to be_empty
    end

    it "logs a notification that can't be delivered and still surfaces the request's own exception" do
      allow_any_instance_of(ExceptionNotifier::EmailNotifier).to receive(:call).and_raise(ArgumentError, "smtp boom")
      allow(Rails.logger).to receive(:warn).and_call_original

      env = request "/boom"

      expect(env["action_dispatch.exception"].message).to eq "boom"
      expect(Rails.logger).to have_received(:warn).with(a_string_including("smtp boom"))
    end
  end

  describe "SMTP settings" do
    it "replaces the app's own rather than layering over them" do
      allow(Rails.application.credentials).to receive(:exception_notification_smtp_settings).and_return(address: "smtp.notifier.test", port: 587, enable_starttls_auto: true)
      allow(ActionMailer::Base).to receive(:smtp_settings).and_return(address: "smtp.app.test", port: 465, ssl: true, tls: true)
      notifier = ExceptionNotifier::EmailNotifier.new(described_class.email_options)

      mail = notifier.create_email(RuntimeError.new("boom"), env: Rack::MockRequest.env_for("/boom"))

      expect(mail.delivery_method.settings).to include(address: "smtp.notifier.test", port: 587, enable_starttls_auto: true, ssl: nil, tls: nil)
    end
  end

  describe "app initializers" do
    it "can add to the defaults rather than replace them" do
      expect(ExceptionNotifier.ignored_exceptions).to include("Dummy::IgnoredError", "ActionController::InvalidAuthenticityToken", "ActiveRecord::RecordNotFound")
    end

    it "can override the email options" do
      expect(ExceptionNotifier.registered_exception_notifier(:email).base_options).to include(delivery_method: :test, email_prefix: "[dummy] ")
    end
  end

  describe "jobs" do
    class FailingJob < ApplicationJob
      def perform(argument) = raise("job boom")
    end

    class RetryingJob < ApplicationJob
      retry_on RuntimeError, attempts: 2, wait: 0
      def perform = raise("retry boom")
    end

    class DiscardingJob < ApplicationJob
      discard_on RuntimeError
      def perform = raise("discard boom")
    end

    it "emails a job's exception with the job's details" do
      expect { FailingJob.perform_now("an argument") }.to raise_error("job boom")

      expect(deliveries.size).to eq 1
      body = deliveries.first.body.to_s
      expect(body).to include "job boom", "FailingJob", "an argument"
    end

    it "emails only once retries are exhausted" do
      job = RetryingJob.new
      job.perform_now
      expect(deliveries).to be_empty

      expect { job.perform_now }.to raise_error("retry boom")
      expect(deliveries.size).to eq 1
    end

    it "filters a job's arguments through the app's filter_parameters" do
      expect { FailingJob.perform_now({ password: "sekritpassword", note: "visible" }) }.to raise_error("job boom")

      body = deliveries.first.body.to_s
      expect(body).not_to include "sekritpassword"
      expect(body).to include "visible"
    end

    it "sends nothing for a discarded job" do
      DiscardingJob.perform_now

      expect(deliveries).to be_empty
    end
  end

  describe "rake" do
    it "emails a failing task's exception once" do
      Rake::Task.define_task(:failing_task) { raise "rake boom" }

      expect { Rake::Task[:failing_task].invoke }.to raise_error("rake boom")

      expect(deliveries.size).to eq 1
      expect(deliveries.first.subject).to include "rake boom"
    end

    it "emails an unknown task" do
      expect { Rake.application.invoke_task("no_such_task") }.to raise_error(RuntimeError, /Don't know how to build task/)

      expect(deliveries.size).to eq 1
    end
  end

  describe "ActionController::Live" do
    class LiveController < ActionController::Base
      include ActionController::Live

      def show
        response.stream.write "partial"
        raise "live boom"
      end
    end

    before do
      Rails.application.routes.prepend { get "/live", to: "live#show" }
      Rails.application.reload_routes!
    end

    it "emails an exception raised after the response started streaming" do
      request "/live"

      expect(deliveries.map(&:subject)).to include a_string_including("live boom")
    end
  end
end
