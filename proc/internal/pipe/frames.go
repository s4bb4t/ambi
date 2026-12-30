package pipe

import (
	"encoding/binary"
	"fmt"
	"io"

	"github.com/s4bb4t/ambi/internal/converter"
)

const (
	headerSize = 24
	maxEdge    = 4096
)

// ReadFrame reads one AMB1 frame. EOF is clean only between frames.
func ReadFrame(reader io.Reader) (converter.Frame, error) {
	var header [headerSize]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil {
		return converter.Frame{}, err
	}
	if string(header[:4]) != "AMB1" {
		return converter.Frame{}, fmt.Errorf("invalid frame magic %q", header[:4])
	}

	width := binary.LittleEndian.Uint32(header[12:16])
	height := binary.LittleEndian.Uint32(header[16:20])
	size := binary.LittleEndian.Uint32(header[20:24])
	if width == 0 || height == 0 || width > maxEdge || height > maxEdge || size != width*height*4 {
		return converter.Frame{}, fmt.Errorf("invalid BGRA frame: %dx%d, %d bytes", width, height, size)
	}

	pixels := make([]byte, size)
	if _, err := io.ReadFull(reader, pixels); err != nil {
		if err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		return converter.Frame{}, fmt.Errorf("read BGRA payload: %w", err)
	}

	return converter.Frame{
		DisplayID: binary.LittleEndian.Uint32(header[4:8]),
		RegionID:  binary.LittleEndian.Uint32(header[8:12]),
		Width:     int(width),
		Height:    int(height),
		BGRA:      pixels,
	}, nil
}
