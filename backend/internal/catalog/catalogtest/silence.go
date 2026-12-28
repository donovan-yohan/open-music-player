package catalogtest

import "encoding/binary"

// Silence returns whole 48kHz stereo MPEG-1 frames with a matching gapless tag.
// No provider data, license or external encoder is needed for transport tests.
func Silence(seconds int) []byte {
	frames := seconds * 48000
	packets := (frames + 576 + 529 + 1151) / 1152
	padding := packets*1152 - 576 - frames
	buf := make([]byte, (packets+1)*384)
	for i := 0; i < len(buf); i += 384 {
		copy(buf[i:], []byte{0xff, 0xfb, 0x94, 0x64})
	}
	tag := buf[36:]
	copy(tag, "Info")
	binary.BigEndian.PutUint32(tag[4:], 3)
	binary.BigEndian.PutUint32(tag[8:], uint32(packets))
	binary.BigEndian.PutUint32(tag[12:], uint32(len(buf)))
	copy(tag[16:], "Lavc")
	tag[37] = 36
	tag[38] = byte(padding >> 8)
	tag[39] = byte(padding)
	return buf
}
