package systray

import (
	"context"
	"time"

	"fyne.io/systray"
	"github.com/nais/device/internal/ioconvenience"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"github.com/sirupsen/logrus"

	"github.com/nais/device/internal/notify"
	"github.com/nais/device/internal/otel"
	"github.com/nais/device/pkg/pb"
)

const ConfigFile = "systray-config.json"

type trayState struct {
	ctx        context.Context
	log        *logrus.Entry
	cfg        Config
	notifier   notify.Notifier
	connection *grpc.ClientConn
	// Only an agent the systray started is shut down on exit.
	ownsAgent bool
}

func (s *trayState) onReady() {
	var err error

	s.connection, err = grpc.NewClient(
		"unix:"+s.cfg.GrpcAddress,
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithStatsHandler(otel.NewGRPCClientHandler(pb.DeviceAgent_Status_FullMethodName)),
	)
	if err != nil {
		s.log.WithError(err).Fatal("unable to connect to naisdevice-agent grpc server")
	}

	client := pb.NewDeviceAgentClient(s.connection)

	gui := NewGUI(s.ctx, s.log, client, s.cfg, s.notifier)

	// TODO: consider conq / errGroup
	go gui.handleStatusStream(s.ctx)
	go gui.handleButtonClicks(s.ctx)
	go gui.EventLoop(s.ctx)
}

func (s *trayState) onExit() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	if s.connection != nil {
		if s.ownsAgent {
			client := pb.NewDeviceAgentClient(s.connection)
			if _, err := client.Shutdown(ctx, &pb.ShutdownRequest{}); err != nil {
				s.log.WithError(err).Warn("shutdown agent")
			}
		}
		ioconvenience.CloseWithLog(s.connection, s.log)
	}
}

func Spawn(ctx context.Context, log *logrus.Entry, cfg Config, notifier notify.Notifier, ownsAgent bool) {
	state := trayState{
		ctx:       ctx,
		log:       log,
		cfg:       cfg,
		notifier:  notifier,
		ownsAgent: ownsAgent,
	}
	// fyne.io/systray never calls onExit on macOS, so call it ourselves.
	systray.Run(state.onReady, nil)
	state.onExit()
}
