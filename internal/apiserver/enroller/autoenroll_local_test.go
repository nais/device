package enroller

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"golang.zx2c4.com/wireguard/wgctrl/wgtypes"

	"github.com/nais/device/internal/apiserver/testdatabase"
	"github.com/nais/device/internal/enroll"
	"github.com/nais/device/pkg/pb"
)

func TestLocalEnroll_RespondsWithAllocatedAddressesAndPeers(t *testing.T) {
	ctx := context.Background()
	db := testdatabase.Setup(t, false)

	responses := make(chan enroll.Response, 1)
	enrollments := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var resp enroll.Response
		require.NoError(t, json.NewDecoder(r.Body).Decode(&resp))
		responses <- resp
	}))
	t.Cleanup(enrollments.Close)

	key, err := wgtypes.GeneratePrivateKey()
	require.NoError(t, err)
	peers := []*pb.Gateway{{Name: "apiserver", PublicKey: key.PublicKey().String(), Endpoint: "192.0.2.1:51820", Ipv4: "10.255.240.1"}}

	l := NewLocalEnroll(db, enrollments.URL, peers, "10.255.240.1:8099")
	err = l.enroll(ctx, enroll.DeviceRequest{
		Platform:           "linux",
		Owner:              "user@example.com",
		Serial:             "serial",
		WireGuardPublicKey: key.PublicKey().String(),
	})
	require.NoError(t, err)

	device, err := db.ReadDeviceBySerialPlatform(ctx, "serial", "linux")
	require.NoError(t, err)
	assert.Equal(t, "user@example.com", device.Username)

	resp := <-responses
	assert.Equal(t, "10.255.240.1:8099", resp.APIServerGRPCAddress)
	assert.Equal(t, device.Ipv4, resp.WireGuardIPv4)
	assert.Equal(t, device.Ipv6, resp.WireGuardIPv6)
	require.Len(t, resp.Peers, 1)
	assert.Equal(t, peers[0].PublicKey, resp.Peers[0].PublicKey)
	assert.Equal(t, peers[0].Endpoint, resp.Peers[0].Endpoint)
	assert.Equal(t, peers[0].Ipv4, resp.Peers[0].Ipv4)
}
