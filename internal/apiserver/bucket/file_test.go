package bucket_test

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/nais/device/internal/apiserver/bucket"
)

func TestFileClient(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gateways.json")
	require.NoError(t, os.WriteFile(path, []byte(`{"gw":{}}`), 0o600))
	modified := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	require.NoError(t, os.Chtimes(path, modified, modified))

	object, err := bucket.NewFileClient(path).Open(context.Background())
	require.NoError(t, err)
	t.Cleanup(func() { _ = object.Close() })

	assert.True(t, modified.Equal(object.LastUpdated()))
	content, err := io.ReadAll(object.Reader())
	require.NoError(t, err)
	assert.Equal(t, `{"gw":{}}`, string(content))
}

func TestFileClient_MissingFile(t *testing.T) {
	_, err := bucket.NewFileClient(filepath.Join(t.TempDir(), "missing.json")).Open(context.Background())
	require.ErrorIs(t, err, os.ErrNotExist)
}
