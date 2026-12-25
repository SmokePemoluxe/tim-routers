package main

// Рукопожатие REALITY. По коду sing-box (GPL-3.0-or-later).

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"reflect"
	"time"
	"unsafe"

	utls "github.com/metacubex/utls"
	"golang.org/x/crypto/hkdf"
)

func (s *server) reality(ctx context.Context, conn net.Conn) (net.Conn, error) {
	var authKey []byte
	verified := false
	var uc *utls.UConn
	cfg := &utls.Config{ServerName: s.sni, InsecureSkipVerify: true, SessionTicketsDisabled: true}
	cfg.VerifyPeerCertificate = func([][]byte, [][]*x509.Certificate) error {
		p, _ := reflect.TypeOf(uc.Conn).Elem().FieldByName("peerCertificates")
		certs := *(*([]*x509.Certificate))(unsafe.Pointer(uintptr(unsafe.Pointer(uc.Conn)) + p.Offset))
		if pub, ok := certs[0].PublicKey.(ed25519.PublicKey); ok {
			h := hmac.New(sha512.New, authKey)
			h.Write(pub)
			verified = hmac.Equal(h.Sum(nil), certs[0].Signature)
		}
		if !verified {
			return errors.New("сервер не прошёл проверку REALITY")
		}
		return nil
	}
	uc = utls.UClient(conn, cfg, s.fp)
	if err := uc.BuildHandshakeState(); err != nil {
		return nil, err
	}
	// Постквантовый ключ X25519MLKEM768 оставляем: новые серверы Xray без него соединение не признают
	hello := uc.HandshakeState.Hello
	hello.SessionId = make([]byte, 32)
	copy(hello.Raw[39:], hello.SessionId)
	copy(hello.SessionId, []byte{26, 12, 22, 0})
	binary.BigEndian.PutUint32(hello.SessionId[4:], uint32(time.Now().Unix()))
	copy(hello.SessionId[8:], s.sid[:])
	ks := uc.HandshakeState.State13.KeyShareKeys
	if ks == nil {
		return nil, errors.New("нет ключа X25519")
	}
	key := ks.Ecdhe
	if key == nil {
		key = ks.MlkemEcdhe
	}
	if key == nil {
		return nil, errors.New("нет ключа X25519")
	}
	var err error
	if authKey, err = key.ECDH(s.pub); err != nil {
		return nil, err
	}
	if _, err = io.ReadFull(hkdf.New(sha256.New, bytes.Clone(authKey), hello.Random[:20], []byte("REALITY")), authKey); err != nil {
		return nil, err
	}
	b, _ := aes.NewCipher(authKey)
	g, _ := cipher.NewGCM(b)
	g.Seal(hello.SessionId[:0], hello.Random[20:], hello.SessionId[:16], hello.Raw)
	copy(hello.Raw[39:], hello.SessionId)
	if err = uc.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if !verified {
		return nil, errors.New("сервер не прошёл проверку REALITY")
	}
	return uc, nil
}
