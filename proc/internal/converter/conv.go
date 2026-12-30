package converter

import "fmt"

type (
	// Frame contains tightly packed BGRA rows, ordered from top to bottom.
	Frame struct {
		DisplayID uint32
		RegionID  uint32
		Width     int
		Height    int
		BGRA      []byte
	}

	// RGB contains the color to preview and send over UDP.
	RGB struct {
		R uint8 `json:"r"`
		G uint8 `json:"g"`
		B uint8 `json:"b"`
	}

	// Converter processes one captured region.
	Converter interface {
		Convert(Frame) (RGB, error)
	}

	// Processor is the converter wired into the Ambi process.
	Processor struct{}
)

// Convert returns the mean RGB of the captured sRGB pixels, rounded per channel.
func (Processor) Convert(frame Frame) (RGB, error) {
	const bytesPerPixel = 4
	pixels := frame.BGRA
	count := len(pixels) / bytesPerPixel
	// Bound the width by the buffer before multiplying the dimensions.
	if frame.Width <= 0 || frame.Height <= 0 || len(pixels)%bytesPerPixel != 0 ||
		frame.Width > count/frame.Height || frame.Width*frame.Height != count {
		return RGB{}, fmt.Errorf("invalid BGRA frame: %dx%d, %d bytes", frame.Width, frame.Height, len(pixels))
	}

	var r, g, b uint64
	for i := 0; i < len(pixels); i += bytesPerPixel {
		pixel := pixels[i : i+bytesPerPixel]
		b += uint64(pixel[0])
		g += uint64(pixel[1])
		r += uint64(pixel[2])
	}

	n := uint64(count)
	return RGB{
		R: uint8((r + n/2) / n),
		G: uint8((g + n/2) / n),
		B: uint8((b + n/2) / n),
	}, nil
}
