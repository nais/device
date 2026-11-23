package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net"
	"net/http"
	_ "net/http/pprof"
	"net/netip"
	"os"
	"strings"
	"time"

	"github.com/kelseyhightower/envconfig"
	"github.com/nais/device/internal/apiserver/api"
	apiauth "github.com/nais/device/internal/apiserver/auth"
	"github.com/nais/device/internal/apiserver/bucket"
	"github.com/nais/device/internal/apiserver/config"
	"github.com/nais/device/internal/apiserver/database"
	"github.com/nais/device/internal/apiserver/enroller"
	"github.com/nais/device/internal/apiserver/gatewayconfigurer"
	"github.com/nais/device/internal/apiserver/ip"
	"github.com/nais/device/internal/apiserver/kolide"
	"github.com/nais/device/internal/apiserver/metrics"
	"github.com/nais/device/internal/logger"
	"github.com/nais/device/internal/otel"
	"github.com/nais/device/internal/program"
	"github.com/nais/device/internal/token"
	"github.com/nais/device/internal/token/azure"
	"github.com/nais/device/internal/token/google"
	"github.com/nais/device/internal/version"
	wg "github.com/nais/device/internal/wireguard"
	"github.com/nais/device/pkg/pb"
	kolidepb "github.com/nais/kolide-event-handler/pkg/pb"
	"github.com/sirupsen/logrus"
	"google.golang.org/grpc"
	"google.golang.org/grpc/keepalive"
)

const (
	intervalWireGuardSync      = 20 * time.Second
	intervalGatewayConfigSync  = 1 * time.Minute
	intervalKolideCacheRefresh = 1 * time.Minute
	intervalKolideFullSync     = 1 * time.Minute
)

func main() {
	cfg := config.DefaultConfig()

	err := envconfig.Process("APISERVER", &cfg)
	if err != nil {
		fmt.Println("unable to process environment variables: %w", err)
		os.Exit(1)
	}

	// sets up default logger
	log := logger.Setup(cfg.LogLevel).WithField("component", "main")

	// serves pprof on localhost:6060/debug/pprof
	go func() {
		log.WithField("err", http.ListenAndServe("localhost:6060", nil)).Info("debug webserver done")
	}()

	err = cfg.Parse() // sets dynamic defaults for some config values
	if err != nil {
		log.WithError(err).Error("parse configuration")
		os.Exit(1)
	}

	err = run(log, cfg)
	if err != nil {
		log.WithError(err).Error("unhandled error")
		os.Exit(1)
	} else {
		log.Info("naisdevice API server has shut down cleanly")
	}
}

func run(log *logrus.Entry, cfg config.Config) error {
	var authenticator apiauth.Authenticator
	var adminAuthenticator apiauth.UsernamePasswordAuthenticator
	var gatewayAuthenticator apiauth.UsernamePasswordAuthenticator
	var prometheusAuthenticator apiauth.UsernamePasswordAuthenticator

	ctx, cancel := program.MainContext(1 * time.Second)
	defer cancel()

	otelCancel, err := otel.SetupOTelSDK(ctx, "naisdevice-apiserver", log)
	if err != nil {
		return fmt.Errorf("setup OTel SDK: %s", err)
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		if err := otelCancel(ctx); err != nil {
			log.WithError(err).Error("shutdown OTel SDK")
		}
		cancel()
	}()

	log.WithFields(version.LogFields).Info("starting naisdevice apiserver")
	log.WithField("WireGuardIPv4Prefix", cfg.WireGuardIPv4Prefix).WithField("WireGuardIPv6Prefix", cfg.WireGuardIPv6Prefix).Info("networks config")

	wireguardPrefix, err := netip.ParsePrefix(cfg.WireGuardNetworkAddress)
	if err != nil {
		return fmt.Errorf("parse wireguard network address: %w", err)
	}

	v4Allocator := ip.NewV4Allocator(wireguardPrefix, []string{cfg.WireGuardIPv4Prefix.Addr().String()})
	v6Allocator := ip.NewV6Allocator(cfg.WireGuardIPv6Prefix)
	db, err := database.New(cfg.DBPath, v4Allocator, v6Allocator, cfg.KolideEventHandlerEnabled, log.WithField("component", "database"))
	if err != nil {
		return fmt.Errorf("initialize database: %w", err)
	}

	err = readd(ctx, db)
	if err != nil {
		log.WithError(err).Error("upsert IPv6")
	} else {
		log.Info("re-added all gateways and devices")
	}

	log.Info("loading user sessions from database...")

	sessions := apiauth.NewSessionStore(db)
	err = sessions.Warmup(ctx)
	if err != nil {
		return fmt.Errorf("warm session cache from database: %w", err)
	}

	var tokenParser token.Parser
	var jitaParser token.Parser
	switch cfg.DeviceAuthenticationProvider {
	case "azure":
		log.Info("fetching Azure OIDC configuration...")
		tokenParser = azure.New(ctx, log, cfg.Azure)
		jitaParser = azure.New(ctx, log, cfg.JITA)

		authenticator = apiauth.NewAuthenticator(tokenParser, jitaParser, db, sessions, log.WithField("component", "azure-authenticator"))
		log.Info("Azure OIDC authenticator configured to authenticate device sessions")
	case "google":
		tokenParser = google.New(ctx, cfg.Google)
		authenticator = apiauth.NewGoogleAuthenticator(tokenParser, db, sessions)
		log.Info("Google OIDC authenticator configured to authenticate device sessions")
	default:
		authenticator = apiauth.NewMockAuthenticator(sessions)
		log.Warn("device authentication DISABLED! Do not run this configuration in production!")
		log.Warn("to enable device authentication, specify auth provider with --device-authentication-provider=azure|google")
	}

	if cfg.WireGuardEnabled {
		log.Info("setting up WireGuard integration...")

		key, err := wg.ReadOrCreatePrivateKey(cfg.WireGuardPrivateKeyPath, log.WithField("component", "wireguard"))
		if err != nil {
			return fmt.Errorf("generate WireGuard private key: %w", err)
		}
		cfg.WireGuardPrivateKey = key

		netConf, err := wg.NewConfigurer(log.WithField("component", "network-configurer"), wg.Interface{
			Name:       "wg0",
			IPv4:       cfg.WireGuardIPv4Prefix,
			IPv6:       cfg.WireGuardIPv6Prefix,
			PrivateKey: cfg.WireGuardPrivateKey.String(),
			ListenPort: 51820,
		}, nil)
		if err != nil {
			return fmt.Errorf("create WireGuard configurer: %w", err)
		}

		err = netConf.SetupInterface()
		if err != nil {
			return fmt.Errorf("setup interface: %w", err)
		}

		wgSync := syncWireGuardConfig(db, netConf, cfg.StaticPeers())
		go untilContextDone(ctx, intervalWireGuardSync, wgSync, log.WithField("component", "wireguard"))
		log.Info("WireGuard successfully configured")
	} else {
		log.Warn("WireGuard integration DISABLED! Do not run this configuration in production!")
	}

	deviceUpdates := make(chan *kolidepb.DeviceEvent, 64)

	if cfg.KolideEventHandlerEnabled {
		if len(cfg.KolideEventHandlerAddress) == 0 {
			return fmt.Errorf("kolide-event-handler-address not configured")
		}

		go func() {
			log.WithField("event_handler_address", cfg.KolideEventHandlerAddress).Info("Kolide event handler stream starting")
			err := kolide.DeviceEventStreamer(ctx,
				log.WithField("component", "kolide-event-handler"),
				cfg.KolideEventHandlerAddress,
				cfg.KolideEventHandlerToken,
				cfg.KolideEventHandlerSecure,
				deviceUpdates,
			)
			if err != nil {
				log.WithError(err).Error("Kolide event streamer finished")
			}
			cancel()
		}()
	}

	var kolideClient kolide.Client
	if cfg.KolideIntegrationEnabled {
		if cfg.KolideAPIToken == "" {
			return fmt.Errorf("kolide integration enabled but no kolide-api-token provided")
		}

		log := log.WithField("component", "kolide-client")
		kolideClient = kolide.New(cfg.KolideAPIToken, log)
	}

	if cfg.AutoEnrollEnabled {
		enrollPeers := append(cfg.StaticPeers(), cfg.APIServerPeer())
		if cfg.AutoEnrollmentsURL != "" {
			e := enroller.NewLocalEnroll(db, cfg.AutoEnrollmentsURL, enrollPeers, cfg.GRPCBindAddress)
			go func() {
				err := e.Run(ctx)
				if err != nil {
					log.WithError(err).Error("run AutoEnroll failed")
					cancel()
				}
			}()
			log.Info("auto-enrollment enabled using local enroller")
		} else {
			log.Info("auto-enrollment enabled using peer-to-peer enroller")
			e, err := enroller.NewAutoEnroll(ctx, db, enrollPeers, cfg.GRPCBindAddress, log.WithField("component", "auto-enroller"))
			if err != nil {
				return err
			}
			go func() {
				err := e.Run(ctx)
				if err != nil {
					log.WithError(err).Error("run AutoEnroll failed")
					cancel()
				}
			}()
		}
	}

	switch cfg.GatewayConfigurer {
	case "bucket":
		buck := bucket.NewClient(cfg.GatewayConfigBucketName, cfg.GatewayConfigBucketObjectName)
		log := log.WithField("component", "gatewayconfigurer").WithField("source", buck)
		updater := gatewayconfigurer.NewGatewayConfigurer(log, db, buck)
		go untilContextDone(ctx, intervalGatewayConfigSync, updater.SyncConfig, log)
	case "file":
		source := bucket.NewFileClient(cfg.GatewayConfigFile)
		log := log.WithField("component", "gatewayconfigurer").WithField("source", source)
		updater := gatewayconfigurer.NewGatewayConfigurer(log, db, source)
		go untilContextDone(ctx, intervalGatewayConfigSync, updater.SyncConfig, log)
	case "metadata":
		log := log.WithField("component", "gatewayconfigurer").WithField("source", "metadata")
		updater := gatewayconfigurer.NewGoogleMetadata(db, log)
		go untilContextDone(ctx, intervalGatewayConfigSync, updater.SyncConfig, log)
	case "none":
		log.Info("gateway configurer disabled, gateways won't be updated")
	default:
		log.Warn("no valid gateway configurer set, gateways won't be updated")
	}

	if cfg.ControlPlaneAuthenticationEnabled {
		apiKeys, err := config.Credentials(cfg.AdminCredentialEntries)
		if err != nil {
			return fmt.Errorf("parse admin credentials: %w", err)
		}

		if len(apiKeys) == 0 {
			return fmt.Errorf("control plane basic authentication enabled, but no admin credentials provided (try --admin-credential-entries)")
		}

		promauth, err := config.Credentials(cfg.PrometheusCredentialEntries)
		if err != nil {
			return fmt.Errorf("parse prometheus credentials: %w", err)
		}

		if len(promauth) == 0 {
			return fmt.Errorf("control plane basic authentication enabled, but no prometheus credentials provided (try --prometheus-credential-entries)")
		}

		adminAuthenticator = apiauth.NewAPIKeyAuthenticator(apiKeys)
		gatewayAuthenticator = apiauth.NewGatewayAuthenticator(db)
		prometheusAuthenticator = apiauth.NewAPIKeyAuthenticator(promauth)

		log.Info("controlplane authentication enabled")
	} else {
		adminAuthenticator = apiauth.NewMockAPIKeyAuthenticator()
		gatewayAuthenticator = apiauth.NewMockAPIKeyAuthenticator()
		prometheusAuthenticator = apiauth.NewMockAPIKeyAuthenticator()

		log.Warn("controlplane authentication DISABLED! Do not run this configuration in production!")
	}

	grpcHandler := api.NewGRPCServer(
		ctx,
		log,
		db,
		authenticator,
		adminAuthenticator,
		gatewayAuthenticator,
		prometheusAuthenticator,
		sessions,
		kolideClient,
		cfg.KolideEventHandlerEnabled,
	)

	opts := []grpc.ServerOption{
		grpc.KeepaliveEnforcementPolicy(keepalive.EnforcementPolicy{MinTime: 9 * time.Second}),
		grpc.StatsHandler(otel.NewGRPCClientHandler(pb.APIServer_GetDeviceConfiguration_FullMethodName, pb.APIServer_GetGatewayConfiguration_FullMethodName)),
	}

	grpcServer := grpc.NewServer(opts...)
	pb.RegisterAPIServerServer(grpcServer, grpcHandler)

	grpcListener, err := net.Listen("tcp", cfg.GRPCBindAddress)
	if err != nil {
		return fmt.Errorf("unable to set up gRPC server: %w", err)
	}

	go func() {
		log.WithField("address", cfg.PrometheusAddr).Info("serving metrics")
		err := metrics.Serve(cfg.PrometheusAddr)
		if err != nil {
			log.WithError(err).Error("metrics server shut down with error; killing apiserver process")
			cancel()
		}
	}()

	go func() {
		log.WithField("address", cfg.GRPCBindAddress).Info("gRPC server starting")
		err := grpcServer.Serve(grpcListener)
		if err != nil {
			log.WithError(err).Error("gRPC server exited with error")
		}
		cancel()
	}()

	if cfg.KolideIntegrationEnabled {
		// sync all devices continuously
		go untilContextDone(ctx, intervalKolideFullSync, grpcHandler.UpdateAllDevices, log.WithField("component", "kolide-device-sync"))
		go untilContextDone(ctx, intervalKolideCacheRefresh, grpcHandler.UpdateKolideChecks, log.WithField("component", "kolide-checks-sync"))
	}

	// initialize gateway metrics
	gateways, err := db.ReadGateways(ctx)
	if err != nil {
		return err
	}
	for _, gateway := range gateways {
		metrics.SetGatewayConnected(gateway.Name, false)
	}

	defer grpcServer.Stop()

	go func() {
		updateDevice := func(event *kolidepb.DeviceEvent) error {
			device, err := db.ReadDeviceByExternalID(ctx, event.GetExternalID())
			if err != nil {
				return fmt.Errorf("read device with external_id=%v: %w", event.GetExternalID(), err)
			}

			kolideDevice, err := kolideClient.GetDevice(ctx, device.ExternalID)
			if err != nil {
				return fmt.Errorf("get kolide device %v: %w", device.ExternalID, err)
			}

			if !strings.EqualFold(kolideDevice.Owner.Email, device.Username) {
				log.WithFields(logrus.Fields{
					"device_serial":      device.Serial,
					"device_platform":    device.Platform,
					"device_username":    device.Username,
					"kolide_owner_email": kolideDevice.Owner.Email,
					"kolide_owner_id":    kolideDevice.OwnerRef.Identifier,
				}).Warn("kolide device owner email does not match enrolled username")
			}

			failures, err := kolideClient.GetDeviceIssues(ctx, device.ExternalID)
			if err != nil {
				return err
			}

			sessions.RefreshDevice(device)

			err = db.LinkKolideDevice(ctx, device.ExternalID, device.Serial, device.Platform)
			if err != nil {
				return err
			}

			err = db.UpdateKolideIssuesForDevice(ctx, device.ExternalID, failures)
			if err != nil {
				return err
			}

			grpcHandler.SendDeviceConfiguration(device)
			grpcHandler.SendAllGatewayConfigurations()
			return nil
		}

		for event := range deviceUpdates {
			if err := updateDevice(event); err != nil {
				if !errors.Is(err, sql.ErrNoRows) {
					log.WithError(err).Error("update device health")
				}
			}
		}
	}()

	<-ctx.Done()

	log.Warn("program context canceled; shutting down")
	return nil
}

func readd(ctx context.Context, db database.Database) error {
	gateways, err := db.ReadGateways(ctx)
	if err != nil {
		return err
	}
	for _, gateway := range gateways {
		if gateway.Ipv6 != "" {
			continue
		}
		if err := db.AddGateway(ctx, gateway); err != nil {
			return err
		}
	}

	devices, err := db.ReadDevices(ctx)
	if err != nil {
		return err
	}
	for _, device := range devices {
		if device.Ipv6 != "" {
			continue
		}
		if err := db.AddDevice(ctx, device); err != nil {
			return err
		}
	}

	return nil
}

func untilContextDone(ctx context.Context, interval time.Duration, f func(context.Context) error, log logrus.FieldLogger) {
	log.WithField("interval", interval.String()).Info("running until context done")
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		if err := f(ctx); err != nil {
			log.WithError(err).Error("run until program done wrapper")
		}

		select {
		case <-ticker.C:
			log.Debug("tick")
		case <-ctx.Done():
			log.Info("context done; stopping")
			return
		}
	}
}

func syncWireGuardConfig(db database.Database, netConf wg.NetworkConfigurer, staticPeers []*pb.Gateway) func(context.Context) error {
	return func(ctx context.Context) error {
		devices, err := db.ReadPeers(ctx)
		if err != nil {
			return fmt.Errorf("reading devices from database: %v", err)
		}

		gateways, err := db.ReadGateways(ctx)
		if err != nil {
			return fmt.Errorf("reading gateways from database: %v", err)
		}

		peers := wg.CastPeerList(staticPeers)
		peers = append(peers, wg.CastPeerList(devices)...)
		peers = append(peers, wg.CastPeerList(gateways)...)

		err = netConf.ApplyWireGuardConfig(peers)
		if err != nil {
			return fmt.Errorf("apply wireguard config: %v", err)
		}

		return nil
	}
}
