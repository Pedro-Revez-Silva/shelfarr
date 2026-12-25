export const SLEEP_MINUTES = [5, 10, 15, 30, 45, 60] as const;

export type SleepClock = { now: () => number; every: (ms: number, tick: () => void) => () => void; after: (ms: number, done: () => void) => () => void };

export const systemClock: SleepClock = {
  now: () => performance.now(),
  every: (ms, tick) => {
    const timer = setInterval(tick, ms);
    return () => clearInterval(timer);
  },
  after: (ms, done) => {
    const timer = setTimeout(done, ms);
    return () => clearTimeout(timer);
  },
};

export type ListeningPlace = { track: number; position: number; duration: number; rate: number; playing: boolean; buffering: boolean; finished: boolean };

export type SleepState = { kind: "off" } | { kind: "minutes"; minutes: number; endsAt: number; remaining: number } | { kind: "chapter"; track: number; end: number };

const OFF: SleepState = { kind: "off" };
const TICK_MS = 250;
const CHAPTER_WINDOW = 1;

export class SleepTimer {
  private readonly clock: SleepClock;
  private readonly expire: () => void;
  private readonly listeners = new Set<() => void>();
  private state: SleepState = OFF;
  private stopTicking: (() => void) | null = null;
  private stopWaiting: (() => void) | null = null;

  constructor(clock: SleepClock, expire: () => void) {
    this.clock = clock;
    this.expire = expire;
  }

  getState = (): SleepState => this.state;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  forMinutes(minutes: number): void {
    this.halt();
    const endsAt = this.clock.now() + minutes * 60_000;
    this.set({ kind: "minutes", minutes, endsAt, remaining: minutes * 60 });
    this.stopTicking = this.clock.every(TICK_MS, () => this.tick());
  }

  untilChapterEnds(track: number, end: number): void {
    this.halt();
    this.set({ kind: "chapter", track, end });
  }

  cancel(): void {
    this.halt();
    this.set(OFF);
  }

  observe(place: ListeningPlace): void {
    const state = this.state;
    if (state.kind !== "chapter") return;
    this.stopWaiting?.();
    this.stopWaiting = null;
    if (place.track !== state.track || place.finished || place.position >= state.end) {
      this.finish();
      return;
    }
    const left = state.end - place.position;
    if (!place.playing || place.buffering || left > CHAPTER_WINDOW || state.end >= place.duration) return;
    this.stopWaiting = this.clock.after((left / place.rate) * 1000, () => this.finish());
  }

  destroy(): void {
    this.halt();
    this.listeners.clear();
  }

  private tick(): void {
    const state = this.state;
    if (state.kind !== "minutes") return;
    const left = Math.max(0, state.endsAt - this.clock.now());
    if (left <= 0) {
      this.finish();
      return;
    }
    const remaining = Math.ceil(left / 1000);
    if (remaining !== state.remaining) this.set({ ...state, remaining });
  }

  private finish(): void {
    this.halt();
    this.set(OFF);
    this.expire();
  }

  private halt(): void {
    this.stopTicking?.();
    this.stopTicking = null;
    this.stopWaiting?.();
    this.stopWaiting = null;
  }

  private set(state: SleepState): void {
    this.state = state;
    for (const listener of [...this.listeners]) listener();
  }
}
