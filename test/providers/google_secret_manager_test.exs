defmodule ExSecrets.Providers.GoogleSecretManagerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mox

  alias ExSecrets.Google.Auth
  alias ExSecrets.GoogleHTTPMock
  alias ExSecrets.Providers.GoogleSecretManager
  alias ExSecrets.Test.UnixSocketServer
  alias ExSecrets.Utils.Crc32c

  setup :set_mox_global
  setup :verify_on_exit!

  @provider "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/pool/providers/prov"
  @sts "https://sts.googleapis.com/v1/token"
  @sm "https://secretmanager.googleapis.com/v1/projects/my-project"

  setup do
    Application.put_env(:ex_secrets, :http_adapter, GoogleHTTPMock)
    Auth.clear_cache()
    GenServer.call(:ex_secrets_cache_store, :clear)

    on_exit(fn ->
      Application.delete_env(:ex_secrets, :providers)
      Application.delete_env(:ex_secrets, :http_adapter)
      Auth.clear_cache()
    end)
  end

  defp configure(extra) do
    config =
      Map.merge(
        %{
          project_id: "my-project",
          secret_name: "my-app--{name}",
          retry_backoff_ms: 0,
          workload_identity: %{audience: @provider, subject_token: {:env, "EXS_TEST_OIDC"}}
        },
        extra
      )

    Application.put_env(:ex_secrets, :providers, %{google_secret_manager: config})
  end

  defp secret_body(value, crc \\ nil) do
    crc = crc || Integer.to_string(Crc32c.checksum(value))
    Poison.encode!(%{name: "x", payload: %{data: Base.encode64(value), dataCrc32c: crc}})
  end

  defp ok(body), do: {:ok, %{status_code: 200, body: body}}
  defp status(code), do: {:ok, %{status_code: code, body: ~s({"error":{"code":#{code}}})}}

  defp expect_sts(token \\ "fed-token", subject \\ "subject-jwt") do
    expect(GoogleHTTPMock, :post, fn @sts, body, headers ->
      assert headers["Content-Type"] == "application/json"
      request = Poison.decode!(body)
      assert request["subjectToken"] == subject
      assert request["audience"] == @provider
      assert request["grantType"] == "urn:ietf:params:oauth:grant-type:token-exchange"
      assert request["subjectTokenType"] == "urn:ietf:params:oauth:token-type:jwt"
      ok(Poison.encode!(%{access_token: token, expires_in: 3600, token_type: "Bearer"}))
    end)
  end

  describe "CRC32C" do
    test "matches the standard check value" do
      assert Crc32c.checksum("123456789") == 0xE3069283
      assert Crc32c.checksum("") == 0
    end
  end

  describe "workload identity" do
    setup do
      System.put_env("EXS_TEST_OIDC", "subject-jwt\n")
      on_exit(fn -> System.delete_env("EXS_TEST_OIDC") end)
    end

    test "exchanges the subject token once and reads secrets with the template" do
      configure(%{})
      expect_sts()

      expect(GoogleHTTPMock, :get, fn url, headers ->
        assert url == "#{@sm}/secrets/my-app--DB_PASSWORD/versions/latest:access"
        assert headers["Authorization"] == "Bearer fed-token"
        ok(secret_body("s3cret"))
      end)

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/my-app--API_KEY/versions/latest:access"
        ok(secret_body("k3y"))
      end)

      assert GoogleSecretManager.fetch("DB_PASSWORD") == {:ok, "s3cret"}
      # Second secret: token comes from the cache, so no second STS call.
      assert GoogleSecretManager.fetch("API_KEY") == {:ok, "k3y"}
    end

    test "secret_names overrides the template, and a function template works" do
      configure(%{secret_names: %{"SECRET_KEY_BASE" => "shared--SECRET_KEY_BASE"}})
      expect_sts()

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/shared--SECRET_KEY_BASE/versions/latest:access"
        ok(secret_body("base"))
      end)

      assert GoogleSecretManager.fetch("SECRET_KEY_BASE") == {:ok, "base"}

      configure(%{secret_name: &("fn-" <> String.downcase(&1)), version: "7"})

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/fn-token/versions/7:access"
        ok(secret_body("t"))
      end)

      assert GoogleSecretManager.fetch("TOKEN") == {:ok, "t"}
    end

    test "regional secrets use the regional endpoint and path" do
      configure(%{location: "europe-west1"})
      expect_sts()

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url ==
                 "https://secretmanager.europe-west1.rep.googleapis.com/v1/projects/my-project/locations/europe-west1/secrets/my-app--X/versions/latest:access"

        ok(secret_body("regional"))
      end)

      assert GoogleSecretManager.fetch("X") == {:ok, "regional"}
    end

    test "maps statuses to reasons and never retries 403 or 404" do
      configure(%{})
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> status(404) end)
      expect(GoogleHTTPMock, :get, fn _, _ -> status(403) end)

      assert GoogleSecretManager.fetch("MISSING") == {:error, :not_found}

      log =
        capture_log(fn ->
          assert GoogleSecretManager.fetch("DENIED") == {:error, :permission_denied}
        end)

      assert log =~ "my-app--DENIED"
      assert log =~ "permission_denied"
      refute log =~ "fed-token"
      refute log =~ "subject-jwt"
    end

    test "retries transport errors and 5xx" do
      configure(%{})
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> {:error, %{reason: :timeout}} end)
      expect(GoogleHTTPMock, :get, fn _, _ -> status(503) end)
      expect(GoogleHTTPMock, :get, fn _, _ -> ok(secret_body("eventually")) end)

      assert GoogleSecretManager.fetch("FLAKY") == {:ok, "eventually"}
    end

    test "gives up after the configured retries" do
      configure(%{retries: 2})
      expect_sts()
      expect(GoogleHTTPMock, :get, 2, fn _, _ -> status(500) end)

      capture_log(fn ->
        assert GoogleSecretManager.fetch("DOWN") == {:error, {:http_error, 500}}
      end)
    end

    test "a 401 drops the cached token and signs in again once" do
      configure(%{})
      expect_sts("old-token")

      expect(GoogleHTTPMock, :get, fn _, %{"Authorization" => "Bearer old-token"} ->
        status(401)
      end)

      expect_sts("new-token")

      expect(GoogleHTTPMock, :get, fn _, %{"Authorization" => "Bearer new-token"} ->
        ok(secret_body("fresh"))
      end)

      assert GoogleSecretManager.fetch("ROTATED") == {:ok, "fresh"}
    end

    test "rejects a payload whose CRC32C does not match" do
      configure(%{})
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> ok(secret_body("tampered", "12345")) end)

      capture_log(fn ->
        assert GoogleSecretManager.fetch("BAD") == {:error, :checksum_mismatch}
      end)
    end

    test "refuses secret ids that could change the request path, before any request" do
      configure(%{})

      capture_log(fn ->
        assert GoogleSecretManager.fetch("../../other") == {:error, :invalid_secret_name}
        assert GoogleSecretManager.fetch("A/B") == {:error, :invalid_secret_name}
        assert GoogleSecretManager.fetch("A?x=1") == {:error, :invalid_secret_name}
      end)
    end

    test "a failed exchange is a token error without the token in it" do
      configure(%{retries: 1})

      expect(GoogleHTTPMock, :post, fn @sts, _, _ -> status(400) end)

      log =
        capture_log(fn ->
          assert {:error, {:token_error, {:http_error, 400}}} = GoogleSecretManager.fetch("X")
        end)

      refute log =~ "subject-jwt"
    end

    test "impersonates a service account when one is configured" do
      configure(%{
        workload_identity: %{
          audience: @provider,
          subject_token: {:env, "EXS_TEST_OIDC"},
          service_account: "reader@my-project.iam.gserviceaccount.com"
        }
      })

      expect_sts("federated")

      expect(GoogleHTTPMock, :post, fn url, body, headers ->
        assert url ==
                 "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/reader@my-project.iam.gserviceaccount.com:generateAccessToken"

        assert headers["Authorization"] == "Bearer federated"
        assert Poison.decode!(body)["scope"] == ["https://www.googleapis.com/auth/cloud-platform"]
        expires = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
        ok(Poison.encode!(%{accessToken: "sa-token", expireTime: expires}))
      end)

      expect(GoogleHTTPMock, :get, fn _, %{"Authorization" => "Bearer sa-token"} ->
        ok(secret_body("via-sa"))
      end)

      assert GoogleSecretManager.fetch("X") == {:ok, "via-sa"}
    end

    test "refuses a service account that is not an email" do
      configure(%{
        workload_identity: %{audience: @provider, subject_token: :fly, service_account: "a/b"}
      })

      capture_log(fn ->
        assert {:error, {:invalid_configuration, :service_account}} =
                 GoogleSecretManager.fetch("X")
      end)
    end
  end

  describe "Fly.io subject token" do
    test "asks the machine API on its socket for a token with the provider audience" do
      socket =
        UnixSocketServer.start("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nfly-jwt")

      configure(%{
        workload_identity: %{audience: @provider, subject_token: {:fly, socket: socket}}
      })

      expect_sts("fed-token", "fly-jwt")
      expect(GoogleHTTPMock, :get, fn _, _ -> ok(secret_body("from-fly")) end)

      assert GoogleSecretManager.fetch("X") == {:ok, "from-fly"}

      assert_received {:unix_request, request}
      assert request =~ "POST /v1/tokens/oidc HTTP/1.0\r\n"
      [_, body] = :binary.split(request, "\r\n\r\n")
      assert Poison.decode!(body) == %{"aud" => "https:" <> @provider}
    end

    test "decodes a chunked reply" do
      socket =
        UnixSocketServer.start(
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nfly-\r\n3\r\njwt\r\n0\r\n\r\n"
        )

      assert ExSecrets.Google.SubjectToken.fetch({:fly, socket: socket}, @provider) ==
               {:ok, "fly-jwt"}
    end

    test "reports a refusal from the machine API" do
      socket = UnixSocketServer.start("HTTP/1.1 403 Forbidden\r\n\r\nno")

      assert ExSecrets.Google.SubjectToken.fetch({:fly, socket: socket}, @provider) ==
               {:error, {:fly_oidc, :permission_denied}}
    end

    test "reports a missing socket" do
      assert {:error, {:fly_oidc, {:socket_error, _}}} =
               ExSecrets.Google.SubjectToken.fetch(
                 {:fly, socket: "/tmp/exs-none.sock"},
                 @provider
               )
    end
  end

  describe "credentials files" do
    setup do
      dir = Path.join(System.tmp_dir!(), "exs-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "an external_account configuration with a file token source", %{dir: dir} do
      token_file = Path.join(dir, "token.json")
      File.write!(token_file, Poison.encode!(%{id_token: "file-jwt"}))

      creds = %{
        type: "external_account",
        audience: @provider,
        subject_token_type: "urn:ietf:params:oauth:token-type:jwt",
        token_url: @sts,
        credential_source: %{
          file: token_file,
          format: %{type: "json", subject_token_field_name: "id_token"}
        }
      }

      creds_path = Path.join(dir, "creds.json")
      File.write!(creds_path, Poison.encode!(creds))

      Application.put_env(:ex_secrets, :providers, %{
        google_secret_manager: %{project_id: "my-project", credentials_path: creds_path}
      })

      expect_sts("fed-token", "file-jwt")

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/PLAIN/versions/latest:access"
        ok(secret_body("from-file"))
      end)

      assert GoogleSecretManager.fetch("PLAIN") == {:ok, "from-file"}
    end

    test "a service account key signs a JWT and supplies the project" do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])

      Application.put_env(:ex_secrets, :providers, %{
        google_secret_manager: %{
          service_account_credentials: %{
            "type" => "service_account",
            "project_id" => "key-project",
            "private_key" => pem,
            "client_email" => "app@key-project.iam.gserviceaccount.com",
            "token_uri" => "https://oauth2.googleapis.com/token"
          }
        }
      })

      expect(GoogleHTTPMock, :post, fn "https://oauth2.googleapis.com/token", body, _ ->
        %{"assertion" => jwt, "grant_type" => grant} = URI.decode_query(body)
        assert grant == "urn:ietf:params:oauth:grant-type:jwt-bearer"
        {:ok, claims} = Joken.peek_claims(jwt)
        assert claims["iss"] == "app@key-project.iam.gserviceaccount.com"
        assert claims["aud"] == "https://oauth2.googleapis.com/token"
        ok(Poison.encode!(%{access_token: "sa-key-token", expires_in: 3599}))
      end)

      expect(GoogleHTTPMock, :get, fn url, %{"Authorization" => "Bearer sa-key-token"} ->
        assert url ==
                 "https://secretmanager.googleapis.com/v1/projects/key-project/secrets/K/versions/latest:access"

        ok(secret_body("legacy"))
      end)

      assert GoogleSecretManager.get("K") == "legacy"
    end
  end

  describe "metadata server" do
    test "uses the instance's default service account" do
      Application.put_env(:ex_secrets, :providers, %{
        google_secret_manager: %{project_id: "my-project", metadata_server: true}
      })

      expect(GoogleHTTPMock, :get, fn url, headers ->
        assert url =~ "metadata.google.internal"
        assert headers["Metadata-Flavor"] == "Google"
        ok(Poison.encode!(%{access_token: "md-token", expires_in: 3000}))
      end)

      expect(GoogleHTTPMock, :get, fn _, %{"Authorization" => "Bearer md-token"} ->
        ok(secret_body("from-metadata"))
      end)

      assert GoogleSecretManager.fetch("M") == {:ok, "from-metadata"}
    end

    test "nothing configured" do
      Application.put_env(:ex_secrets, :providers, %{google_secret_manager: %{}})

      capture_log(fn ->
        assert GoogleSecretManager.fetch("X") == {:error, :not_configured}
      end)
    end
  end

  describe "writing" do
    test "creates the secret if needed and adds a version with its checksum" do
      System.put_env("EXS_TEST_OIDC", "subject-jwt")
      on_exit(fn -> System.delete_env("EXS_TEST_OIDC") end)
      configure(%{})
      expect_sts()

      expect(GoogleHTTPMock, :post, fn url, body, _ ->
        assert url == "#{@sm}/secrets?secretId=my-app--NEW"
        assert Poison.decode!(body) == %{"replication" => %{"automatic" => %{}}}
        status(409)
      end)

      expect(GoogleHTTPMock, :post, fn url, body, _ ->
        assert url == "#{@sm}/secrets/my-app--NEW:addVersion"
        payload = Poison.decode!(body)["payload"]
        assert Base.decode64!(payload["data"]) == "value"
        assert payload["dataCrc32c"] == Integer.to_string(Crc32c.checksum("value"))
        ok("{}")
      end)

      assert GoogleSecretManager.set("NEW", "value") == :ok
    end
  end

  describe "ExSecrets.fetch/2 with a provider list" do
    setup do
      System.put_env("EXS_TEST_OIDC", "subject-jwt")
      configure(%{})

      on_exit(fn ->
        System.delete_env("EXS_TEST_OIDC")
        System.delete_env("EXS_LIST_KEY")
      end)
    end

    test "falls back to the environment only when the secret does not exist" do
      System.put_env("EXS_LIST_KEY", "from-env")
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> status(404) end)

      assert ExSecrets.fetch("EXS_LIST_KEY", provider: [:google_secret_manager, :system_env]) ==
               {:ok, "from-env"}
    end

    test "does not fall back when Secret Manager refuses" do
      System.put_env("EXS_LIST_KEY", "stale-env")
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> status(403) end)

      capture_log(fn ->
        assert ExSecrets.fetch("EXS_LIST_KEY", provider: [:google_secret_manager, :system_env]) ==
                 {:error, :permission_denied}
      end)
    end

    test "warns when the environment still holds a value Secret Manager provides" do
      System.put_env("EXS_LIST_KEY", "old")
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> ok(secret_body("new")) end)

      log =
        capture_log(fn ->
          assert ExSecrets.get("EXS_LIST_KEY", provider: [:google_secret_manager, :system_env]) ==
                   "new"
        end)

      assert log =~ "EXS_LIST_KEY"
      assert log =~ "also set in the environment"
      refute log =~ "old"
    end

    test "version: reads another version, cached apart from the current value" do
      expect_sts()

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/my-app--EXS_V_CACHE/versions/latest:access"
        ok(secret_body("new"))
      end)

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/my-app--EXS_V_CACHE/versions/previous:access"
        ok(secret_body("old"))
      end)

      expect(GoogleHTTPMock, :get, fn url, _ ->
        assert url == "#{@sm}/secrets/my-app--EXS_V_CACHE/versions/3:access"
        ok(secret_body("three"))
      end)

      gsm = [provider: :google_secret_manager]
      assert ExSecrets.fetch("EXS_V_CACHE", gsm) == {:ok, "new"}
      assert ExSecrets.fetch("EXS_V_CACHE", gsm ++ [version: "previous"]) == {:ok, "old"}
      assert ExSecrets.fetch("EXS_V_CACHE", gsm ++ [version: 3]) == {:ok, "three"}

      # All three now come from the cache: no further requests, and "previous"
      # did not replace the current value.
      assert ExSecrets.fetch("EXS_V_CACHE", gsm) == {:ok, "new"}
      assert ExSecrets.get("EXS_V_CACHE", gsm) == "new"
      assert ExSecrets.fetch("EXS_V_CACHE", gsm ++ [version: "previous"]) == {:ok, "old"}
      assert ExSecrets.fetch("EXS_V_CACHE", gsm ++ [version: "3"]) == {:ok, "three"}
    end

    test "a disabled version and a missing alias are quiet errors, and are not cached" do
      expect_sts()

      expect(GoogleHTTPMock, :get, fn _, _ ->
        {:ok,
         %{
           status_code: 400,
           body:
             ~s({"error":{"code":400,"status":"FAILED_PRECONDITION","message":"Secret Version [x/versions/1] is in DISABLED state."}})
         }}
      end)

      expect(GoogleHTTPMock, :get, fn _, _ ->
        {:ok,
         %{
           status_code: 404,
           body:
             ~s({"error":{"code":404,"status":"NOT_FOUND","message":"has no alias [previous]"}})
         }}
      end)

      expect(GoogleHTTPMock, :get, fn _, _ -> status(400) end)

      log =
        capture_log(fn ->
          assert ExSecrets.fetch("EXS_V_ERRORS", provider: :google_secret_manager, version: 1) ==
                   {:error, :disabled}

          assert ExSecrets.fetch("EXS_V_ERRORS",
                   provider: :google_secret_manager,
                   version: "previous"
                 ) == {:error, :not_found}

          # Any other 400 is still an HTTP error, and is logged with the version.
          assert ExSecrets.fetch("EXS_V_ERRORS", provider: :google_secret_manager, version: "2") ==
                   {:error, {:http_error, 400}}
        end)

      refute log =~ "disabled"
      refute log =~ "not_found"
      assert log =~ ~s|"my-app--EXS_V_ERRORS" (version 2)|
    end

    test "providers without versions are skipped for a versioned read" do
      System.put_env("EXS_LIST_KEY", "from-env")
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> status(404) end)

      assert ExSecrets.fetch("EXS_LIST_KEY",
               provider: [:google_secret_manager, :system_env],
               version: "previous"
             ) == {:error, :not_found}

      assert ExSecrets.fetch("EXS_LIST_KEY", provider: :system_env, version: "previous") ==
               {:error, :not_found}
    end

    test "an invalid version is refused before any request" do
      assert ExSecrets.fetch("EXS_V_INVALID", provider: :google_secret_manager, version: "") ==
               {:error, {:invalid_option, :version}}

      assert ExSecrets.fetch("EXS_V_INVALID", provider: :google_secret_manager, version: 0) ==
               {:error, {:invalid_option, :version}}

      capture_log(fn ->
        assert GoogleSecretManager.fetch("X", version: "../../other") ==
                 {:error, {:invalid_configuration, :version_option}}
      end)
    end

    test "fetch! raises without revealing anything" do
      expect_sts()
      expect(GoogleHTTPMock, :get, fn _, _ -> status(403) end)

      capture_log(fn ->
        error =
          assert_raise ExSecrets.Exceptions.SecretNotAvailable, fn ->
            ExSecrets.fetch!("EXS_LIST_KEY", provider: :google_secret_manager)
          end

        assert Exception.message(error) ==
                 ~s(secret "EXS_LIST_KEY" is not available: :permission_denied)
      end)
    end
  end
end
