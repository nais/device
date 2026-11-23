// fakeidp imitates the parts of Microsoft Entra ID that naisdevice uses, for VM tests.
// It approves every authorization request immediately, so no browser is needed.
package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/lestrrat-go/jwx/jwa"
	"github.com/lestrrat-go/jwx/jwk"
	"github.com/lestrrat-go/jwx/jwt"
)

type identity struct {
	email  string
	oid    string
	groups []string
}

type authorization struct {
	tenant        string
	audience      string
	codeChallenge string
}

type server struct {
	user       identity
	signingKey jwk.Key
	publicKeys jwk.Set

	mu    sync.Mutex
	codes map[string]authorization
}

func main() {
	listen := flag.String("listen", ":443", "listen address")
	certFile := flag.String("cert", "", "TLS certificate")
	keyFile := flag.String("key", "", "TLS private key")
	email := flag.String("email", "user@example.com", "preferred_username of the signed-in user")
	oid := flag.String("oid", "00000000-0000-0000-0000-000000000001", "object ID of the signed-in user")
	groups := flag.String("groups", "", "comma-separated group IDs of the signed-in user")
	flag.Parse()

	srv, err := newServer(identity{email: *email, oid: *oid, groups: strings.Split(*groups, ",")})
	if err != nil {
		log.Fatal(err)
	}

	log.Printf("listening on %s", *listen)
	log.Fatal(http.ListenAndServeTLS(*listen, *certFile, *keyFile, srv.handler()))
}

func newServer(user identity) (*server, error) {
	rsaKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		return nil, fmt.Errorf("generate signing key: %w", err)
	}

	signingKey, err := jwk.New(rsaKey)
	if err != nil {
		return nil, fmt.Errorf("create signing JWK: %w", err)
	}
	publicKey, err := jwk.New(&rsaKey.PublicKey)
	if err != nil {
		return nil, fmt.Errorf("create public JWK: %w", err)
	}
	for _, key := range []jwk.Key{signingKey, publicKey} {
		if err := key.Set(jwk.KeyIDKey, "fakeidp"); err != nil {
			return nil, fmt.Errorf("set key ID: %w", err)
		}
		if err := key.Set(jwk.AlgorithmKey, jwa.RS256); err != nil {
			return nil, fmt.Errorf("set key algorithm: %w", err)
		}
	}
	publicKeys := jwk.NewSet()
	publicKeys.Add(publicKey)

	return &server{
		user:       user,
		signingKey: signingKey,
		publicKeys: publicKeys,
		codes:      map[string]authorization{},
	}, nil
}

func (s *server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{tenant}/oauth2/v2.0/authorize", s.authorize)
	mux.HandleFunc("POST /{tenant}/oauth2/v2.0/token", s.token)
	mux.HandleFunc("GET /{tenant}/discovery/keys", s.keys)
	mux.HandleFunc("GET /{tenant}/discovery/v2.0/keys", s.keys)
	return logRequests(mux)
}

func (s *server) authorize(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	redirectURI, err := url.Parse(query.Get("redirect_uri"))
	if err != nil || redirectURI.String() == "" {
		http.Error(w, "invalid redirect_uri", http.StatusBadRequest)
		return
	}
	if query.Get("code_challenge_method") != "S256" || query.Get("code_challenge") == "" {
		http.Error(w, "PKCE with S256 is required", http.StatusBadRequest)
		return
	}

	code := rand.Text()
	s.mu.Lock()
	s.codes[code] = authorization{
		tenant:        r.PathValue("tenant"),
		audience:      audience(query.Get("scope"), query.Get("client_id")),
		codeChallenge: query.Get("code_challenge"),
	}
	s.mu.Unlock()

	params := redirectURI.Query()
	params.Set("code", code)
	params.Set("state", query.Get("state"))
	redirectURI.RawQuery = params.Encode()
	http.Redirect(w, r, redirectURI.String(), http.StatusFound)
}

func (s *server) token(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseForm(); err != nil {
		http.Error(w, "invalid form", http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	auth, ok := s.codes[r.PostForm.Get("code")]
	delete(s.codes, r.PostForm.Get("code"))
	s.mu.Unlock()
	if !ok || auth.tenant != r.PathValue("tenant") {
		http.Error(w, "unknown code", http.StatusBadRequest)
		return
	}

	verifierHash := sha256.Sum256([]byte(r.PostForm.Get("code_verifier")))
	if base64.RawURLEncoding.EncodeToString(verifierHash[:]) != auth.codeChallenge {
		http.Error(w, "code_verifier does not match code_challenge", http.StatusBadRequest)
		return
	}

	issuer := fmt.Sprintf("https://%s/%s/v2.0", r.Host, auth.tenant)
	accessToken, err := s.sign(issuer, auth.audience)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"access_token": accessToken,
		"id_token":     accessToken,
		"token_type":   "Bearer",
		"expires_in":   int(time.Hour.Seconds()),
	})
}

func (s *server) keys(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(s.publicKeys)
}

func (s *server) sign(issuer, audience string) (string, error) {
	now := time.Now()
	tok := jwt.New()
	claims := map[string]any{
		jwt.IssuerKey:        issuer,
		jwt.AudienceKey:      audience,
		jwt.SubjectKey:       s.user.oid,
		jwt.IssuedAtKey:      now,
		jwt.NotBeforeKey:     now,
		jwt.ExpirationKey:    now.Add(time.Hour),
		"oid":                s.user.oid,
		"preferred_username": s.user.email,
		"groups":             s.user.groups,
	}
	for name, value := range claims {
		if err := tok.Set(name, value); err != nil {
			return "", fmt.Errorf("set claim %s: %w", name, err)
		}
	}

	signed, err := jwt.Sign(tok, jwa.RS256, s.signingKey)
	if err != nil {
		return "", fmt.Errorf("sign token: %w", err)
	}
	return string(signed), nil
}

// audience returns the resource of an "<app ID>/.default" scope, as Entra ID does.
func audience(scope, clientID string) string {
	for s := range strings.FieldsSeq(scope) {
		if resource, ok := strings.CutSuffix(s, "/.default"); ok {
			return resource
		}
	}
	return clientID
}

func logRequests(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		log.Printf("%s %s", r.Method, r.URL.Path)
		next.ServeHTTP(w, r)
	})
}
