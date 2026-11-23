package enroller

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"time"

	"github.com/nais/device/internal/apiserver/database"
	"github.com/nais/device/internal/enroll"
	"github.com/nais/device/internal/ioconvenience"
	"github.com/nais/device/pkg/pb"
	"github.com/sirupsen/logrus"
)

type localEnroller struct {
	db                   database.Database
	log                  logrus.FieldLogger
	enrollmentsURL       string
	peers                []*pb.Gateway
	apiServerGRPCAddress string
}

func NewLocalEnroll(db database.Database, enrollmentsURL string, peers []*pb.Gateway, apiServerGRPCAddress string) localEnroller {
	if enrollmentsURL == "" {
		enrollmentsURL = "http://localhost:8081/enrollments"
	}
	return localEnroller{
		db:                   db,
		log:                  logrus.WithField("component", "local_enroller"),
		enrollmentsURL:       enrollmentsURL,
		peers:                peers,
		apiServerGRPCAddress: apiServerGRPCAddress,
	}
}

var _ AutoEnroller = &localEnroller{}

func (l *localEnroller) Run(ctx context.Context) error {
	l.log.Info("local enroller: running")
	for {
		select {
		case <-ctx.Done():
			l.log.Info("local enroller: shutting down")
			return nil
		case <-time.After(500 * time.Millisecond):
			enrollments, err := l.getEnrollments(ctx)
			if err != nil {
				l.log.WithError(err).Error("local enroller: error getting enrollments")
				continue
			}
			for _, enrollment := range enrollments {
				if err := l.enroll(ctx, enrollment); err != nil {
					l.log.WithError(err).Error("local enroller: error enrolling device")
				}
			}
		}
	}
}

func (l *localEnroller) getEnrollments(ctx context.Context) ([]enroll.DeviceRequest, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, l.enrollmentsURL, nil)
	if err != nil {
		msg := "local enroller: error creating request"
		l.log.WithError(err).Error(msg)
		return nil, fmt.Errorf("%s", msg)
	}

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		msg := "local enroller: error fetching enrollments"
		l.log.WithError(err).Error(msg)
		return nil, fmt.Errorf("%s", msg)
	}
	defer ioconvenience.CloseWithLog(resp.Body, l.log)

	if resp.StatusCode != http.StatusOK {
		msg := "local enroller: non-200 response fetching enrollments"
		l.log.WithField("status", resp.StatusCode).Error(msg)
		return nil, fmt.Errorf("%s", msg)
	}

	var enrollments []enroll.DeviceRequest
	if err := json.NewDecoder(resp.Body).Decode(&enrollments); err != nil {
		msg := "local enroller: error decoding enrollments"
		l.log.WithError(err).Error(msg)
		return nil, fmt.Errorf("%s", msg)
	}

	return enrollments, nil
}

func (l *localEnroller) enroll(ctx context.Context, enrollment enroll.DeviceRequest) error {
	normalizedPublicKey, err := enroll.NormalizeWireGuardPublicKey(enrollment.WireGuardPublicKey)
	if err != nil {
		msg := "local enroller: invalid wireguard public key"
		l.log.WithError(err).Error(msg)
		return fmt.Errorf("%s: %w", msg, err)
	}

	device := &pb.Device{
		Username:  enrollment.Owner,
		Serial:    enrollment.Serial,
		Platform:  enrollment.Platform,
		PublicKey: normalizedPublicKey,
	}

	if err := l.db.AddDevice(ctx, device); err != nil {
		return fmt.Errorf("local enroller: add device: %w", err)
	}

	device, err = l.db.ReadDeviceBySerialPlatform(ctx, enrollment.Serial, enrollment.Platform)
	if err != nil {
		return fmt.Errorf("local enroller: read device: %w", err)
	}

	payload, err := json.Marshal(&enroll.Response{
		APIServerGRPCAddress: l.apiServerGRPCAddress,
		WireGuardIPv4:        device.Ipv4,
		WireGuardIPv6:        device.Ipv6,
		Peers:                l.peers,
	})
	if err != nil {
		msg := "local enroller: error marshalling enrollment response"
		l.log.WithError(err).Error(msg)
		return fmt.Errorf("%s", msg)
	}

	httpResp, err := http.NewRequestWithContext(ctx, http.MethodPost, l.enrollmentsURL, bytes.NewBuffer(payload))
	if err != nil {
		msg := "local enroller: error creating response request"
		l.log.WithError(err).Error(msg)
		return fmt.Errorf("%s", msg)
	}

	resp, err := http.DefaultClient.Do(httpResp)
	if err != nil {
		msg := "local enroller: error sending enrollment response"
		l.log.WithError(err).Error(msg)
		return fmt.Errorf("%s", msg)
	}
	defer ioconvenience.CloseWithLog(resp.Body, l.log)
	if resp.StatusCode != http.StatusOK {
		msg := "local enroller: non-200 response sending enrollment response"
		l.log.WithField("status", resp.StatusCode).Error(msg)
		return fmt.Errorf("%s", msg)
	}

	l.log.WithField("enrollment", enrollment).Info("local enroller: successfully added device to database")
	return nil
}
