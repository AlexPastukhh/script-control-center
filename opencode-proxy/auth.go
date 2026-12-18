package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"fmt"
	"net/http"
)

type authenticator struct {
	username string
	passHash [sha256.Size]byte
}

func newAuthenticator(username, password string) *authenticator {
	return &authenticator{
		username: username,
		passHash: sha256.Sum256([]byte(password)),
	}
}

func (a *authenticator) authorized(r *http.Request) bool {
	user, password, ok := r.BasicAuth()
	if !ok {
		return false
	}
	passHash := sha256.Sum256([]byte(password))
	userOK := subtle.ConstantTimeCompare([]byte(user), []byte(a.username)) == 1
	passOK := subtle.ConstantTimeCompare(passHash[:], a.passHash[:]) == 1
	return userOK && passOK
}

// GenerateIndependentPassword returns 32 cryptographically random bytes encoded as 43 base64url
// characters (256 bits of entropy), suitable for the independent Windows proxy credential.
func GenerateIndependentPassword() (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate independent password: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(raw[:]), nil
}
