package bucket

import (
	"context"
	"fmt"
	"io"
	"os"
	"time"
)

type fileClient struct {
	path string
}

type fileObject struct {
	file     *os.File
	modified time.Time
}

// NewFileClient reads the object from a local file, using its modification time as the update time.
func NewFileClient(path string) Client {
	return &fileClient{path: path}
}

func (f *fileClient) Open(context.Context) (Object, error) {
	file, err := os.Open(f.path)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", f.path, err)
	}

	info, err := file.Stat()
	if err != nil {
		_ = file.Close()
		return nil, fmt.Errorf("stat %s: %w", f.path, err)
	}

	return &fileObject{file: file, modified: info.ModTime()}, nil
}

func (f *fileClient) String() string {
	return "file:" + f.path
}

func (o *fileObject) LastUpdated() time.Time {
	return o.modified
}

func (o *fileObject) Reader() io.Reader {
	return o.file
}

func (o *fileObject) Close() error {
	return o.file.Close()
}
