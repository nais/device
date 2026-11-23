package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	codeverifier "github.com/nirasan/go-oauth-pkce-code-verifier"
	"github.com/sirupsen/logrus"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"golang.org/x/oauth2"

	"github.com/nais/device/internal/token"
	"github.com/nais/device/internal/token/azure"
)

const (
	tenant   = "62366534-1ec3-4962-8869-9b5535279d0b"
	clientID = "8086d321-c6d3-4398-87da-0d54e3d93967"
	apiAppID = "6e45010d-2637-4a40-b91d-d4cbb451fb57"
)

func TestLoginProducesTokenAcceptedByAzureParser(t *testing.T) {
	tests := []struct {
		name           string
		wrongVerifier  bool
		wantExchangeOK bool
	}{
		{name: "valid PKCE login", wantExchangeOK: true},
		{name: "wrong code verifier is rejected", wrongVerifier: true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ctx := context.Background()
			srv, err := newServer(identity{email: "user@example.com", oid: "oid-1", groups: []string{"group-a"}})
			require.NoError(t, err)
			idp := httptest.NewServer(srv.handler())
			t.Cleanup(idp.Close)

			cfg := oauth2.Config{
				ClientID:    clientID,
				Scopes:      []string{"openid", apiAppID + "/.default", "offline_access"},
				RedirectURL: "http://localhost/auth/azure",
				Endpoint: oauth2.Endpoint{
					AuthURL:  idp.URL + "/" + tenant + "/oauth2/v2.0/authorize",
					TokenURL: idp.URL + "/" + tenant + "/oauth2/v2.0/token",
				},
			}
			verifier, err := codeverifier.CreateCodeVerifier()
			require.NoError(t, err)

			code := authorize(t, cfg.AuthCodeURL("state-1",
				oauth2.SetAuthURLParam("code_challenge_method", "S256"),
				oauth2.SetAuthURLParam("code_challenge", verifier.CodeChallengeS256()),
			))

			sentVerifier := verifier.String()
			if tt.wrongVerifier {
				sentVerifier = "wrong"
			}
			tok, err := cfg.Exchange(ctx, code, oauth2.SetAuthURLParam("code_verifier", sentVerifier))
			if !tt.wantExchangeOK {
				require.Error(t, err)
				return
			}
			require.NoError(t, err)

			host := strings.TrimPrefix(idp.URL, "http://")
			parser := azure.New(ctx, logrus.NewEntry(logrus.New()), token.Config{
				ClientID: apiAppID,
				Issuer:   "https://" + host + "/" + tenant + "/v2.0",
				Endpoint: idp.URL + "/" + tenant + "/discovery/keys",
			})
			user, err := parser.ParseString(tok.AccessToken)
			require.NoError(t, err)
			assert.Equal(t, "user@example.com", user.Email)
			assert.Equal(t, "oid-1", user.ID)
			assert.Equal(t, []string{"allUsers", "group-a"}, user.Groups)
		})
	}
}

func authorize(t *testing.T, authURL string) string {
	t.Helper()
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Get(authURL)
	require.NoError(t, err)
	t.Cleanup(func() { _ = resp.Body.Close() })
	require.Equal(t, http.StatusFound, resp.StatusCode)

	location, err := url.Parse(resp.Header.Get("Location"))
	require.NoError(t, err)
	assert.Equal(t, "state-1", location.Query().Get("state"))
	return location.Query().Get("code")
}
