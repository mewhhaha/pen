// The audio thread owns only copied PCM. The mixer sends a bounded number
// of interleaved stereo blocks and replenishes them on consumption.
class PenSpeaker extends AudioWorkletProcessor {
  constructor() {
    super();
    this.queue = [];
    this.offset = 0;
    this.playing = false;
    this.port.onmessage = ({ data }) => this.queue.push(data);
  }

  process(inputs, [[left, right]]) {
    let i = 0;
    while (i < left.length) {
      const block = this.queue[0];
      if (!block) {
        if (this.playing) this.port.postMessage(-1);
        this.playing = false;
        break; // The browser clears both output channels before each call.
      }
      this.playing = true;
      while (i < left.length && this.offset < block.length) {
        left[i] = block[this.offset++];
        right[i++] = block[this.offset++];
      }
      if (this.offset === block.length) {
        this.queue.shift();
        this.offset = 0;
        this.port.postMessage(block.length / 2);
      }
    }
    return true;
  }
}
registerProcessor('pen-speaker', PenSpeaker);
