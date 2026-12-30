#include "../src/native/audio/AirVoiceMeter.h"
#include <assert.h>
#include "../src/native/tweak/AirVoiceSession.h"

int main(void) {
    for (int tag = 6; tag <= 8; ++tag)
        assert(AVRouteControl(tag, 0, 0, 1) == AVForward);
    assert(AVRouteControl(6, 1, 1, 0) == AVForward);
    assert(AVRouteControl(6, 1, 0, 1) == AVForward);
    assert(AVRouteControl(7, 1, 1, 0) == AVDefer);
    assert(AVRouteControl(7, 1, 0, 1) == AVStop);
    assert(AVRouteControl(7, 1, 0, 0) == AVIgnore);
    assert(AVRouteControl(8, 1, 0, 0) == AVCancel);
    int16_t pcm[3200] = {0};
    assert(AVCheckPCM(sizeof pcm, AVMeasure(pcm, sizeof pcm)));
    pcm[0] = -32768;
    AVMeter m = AVMeasure(pcm, sizeof pcm);
    assert(m.peak == 32768 && m.rms == 579);
    for (unsigned i = 0; i < 3200; i++) pcm[i] = i % 2 ? -1200 : 1200;
    m = AVMeasure(pcm, sizeof pcm);
    assert(m.peak == 1200 && m.rms == 1200);
    assert(!AVCheckPCM(sizeof pcm, m));
    assert(AVCheckPCM(6398, m) && AVCheckPCM(6401, m) && AVCheckPCM(1920002, m));
    unsigned char wav[6444] = "RIFF\x24\x19\0\0WAVEfmt \x10\0\0\0\1\0\1\0\x80\x3e\0\0\0\x7d\0\0\2\0\x10\0" "data\0\x19\0\0";
    assert(AVValidWav(wav, sizeof wav, sizeof pcm));
    assert(!AVValidWav(wav, sizeof wav - 1, sizeof pcm));
    for (int i = 0; i < 44; ++i) {
        wav[i] ^= 1;
        assert(!AVValidWav(wav, sizeof wav, sizeof pcm));
        wav[i] ^= 1;
    }
}
