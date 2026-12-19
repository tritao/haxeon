import haxeon.platform.app.Runtime;

import haxeon.audio.AudioEvent;
import haxeon.audio.AudioEventSubscription;
import haxeon.audio.AudioEvents;
import haxeon.audio.Bus;
import haxeon.audio.BusConcurrencyOptions;
import haxeon.audio.BusEffect;
import haxeon.audio.Clip;
import haxeon.audio.DeviceOptions;
import haxeon.audio.EffectParameter;
import haxeon.audio.Enums.VoiceStealPolicy;
import haxeon.audio.GainLimits;
import haxeon.audio.MixSnapshot;
import haxeon.audio.Mixer;
import haxeon.audio.PcmFormat;
import haxeon.audio.Voice;
import haxeon.audio.VoiceOptions;
import haxeon.audio.playback.AudioBank;
import haxeon.audio.playback.AudioBankEntry;
import haxeon.audio.playback.AudioCue;
import haxeon.audio.playback.AudioCueOptions;
import haxeon.audio.playback.AudioPlayOptions;
import haxeon.audio.playback.AudioTrack;
import haxeon.audio.playback.AudioTrackOptions;
import haxeon.audio.playback.AudioTrackPlayer;
import haxeon.audio.playback.AudioTransitionOptions;
import haxeon.audio.soundfont.SoundFont;
import haxeon.audio.soundfont.SoundFontCache;
import haxeon.audio.spatial.AudioEmitter;
import haxeon.audio.spatial.Cone;
import haxeon.audio.spatial.DistanceLimits;
import haxeon.audio.spatial.Vector3;
import haxeon.platform.resource.Resource;
import haxeon.platform.resource.ResourceCache;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;
import nativekit.ffi.NativeKitTypes;
import std.bytes.Bytes;
import std.fs.Files;

class MixerTests {
	static function tinyWav():Bytes {
		var bytes = Bytes.alloc(52);
		var text = "RIFF";
		for (index in 0...text.length)
			bytes.set(index, text.charCodeAt(index));
		bytes.set(4, 44);
		for (index in 0...4)
			bytes.set(8 + index, "WAVE".charCodeAt(index));
		for (index in 0...4)
			bytes.set(12 + index, "fmt ".charCodeAt(index));
		bytes.set(16, 16);
		bytes.set(20, 1);
		bytes.set(22, 1);
		bytes.set(24, 0x40);
		bytes.set(25, 0x1f);
		bytes.set(28, 0x40);
		bytes.set(29, 0x1f);
		bytes.set(32, 1);
		bytes.set(34, 8);
		for (index in 0...4)
			bytes.set(36 + index, "data".charCodeAt(index));
		bytes.set(40, 8);
		for (index in 0...8)
			bytes.set(44 + index, 128);
		return bytes;
	}

	static function verifyPcmClip(data:Bytes, channels:Int, format:PcmFormat, frames:Int):Void {
		var clip = Clip.fromPcm(data, 48000, channels, format).unwrap();
		var voice = clip.createVoice();
		clip.dispose();
		var duration = voice.lengthSeconds();
		voice.dispose();
		if ((duration - frames / 48000.0).abs() > 0.000001)
			throw new Exception("PCM clip duration did not match its frame count");
	}

	static function verifyPcmClips():Void {
		verifyPcmClip(Bytes.alloc(481), 1, Unsigned8, 481);
		verifyPcmClip(Bytes.alloc(1920), 2, Signed16LE, 480);
		verifyPcmClip(Bytes.alloc(3840), 2, Float32LE, 480);
		var rejected = false;
		try _ = Clip.fromPcm(Bytes.alloc(3), 48000, 2, Signed16LE)
		catch (error:haxeon.platform.BindingError) {
			rejected = error.kind == haxeon.platform.BindingErrorKind.InvalidArgument;
		}
		if (!rejected)
			throw new Exception("Incomplete PCM frame should raise InvalidArgument");
	}

	/** Content a decoder cannot read, and a SoundFont file that cannot be leased, are answers, not mistakes. */
	static function verifyLoadErrors():Void {
		var notAudio = Bytes.ofString("not audio, not a bank");
		if (!Clip.fromMemory(notAudio).match(Err(InvalidData(_))))
			throw new Exception("Clip.fromMemory of bytes that are not audio should be InvalidData");
		if (!Clip.fromFile("/nonexistent/haxeon-audio-smoke.wav").match(Err(NotFound)))
			throw new Exception("Clip.fromFile of a missing file should be NotFound");
		if (!SoundFont.fromMemory(notAudio).match(Err(InvalidData(_))))
			throw new Exception("SoundFont.fromMemory of bytes that are not a bank should be InvalidData");
		var directory = "build/soundfonts";
		Files.createDirectory(directory).unwrap();
		Files.writeText('$directory/not-a-bank.sf2', "not a bank").unwrap();
		var cache = new SoundFontCache(1, 8);
		var answers = [
			cache.acquire('$directory/missing.sf2').match(Err(File(NotFound))),
			cache.acquire(directory).match(Err(File(IsADirectory))),
			cache.acquire('$directory/not-a-bank.sf2').match(Err(TooLarge)),
		];
		cache.dispose();
		cache = new SoundFontCache();
		answers.push(cache.acquire('$directory/not-a-bank.sf2').match(Err(Decode(InvalidData(_)))));
		answers.push(cache.acquire('$directory/./not-a-bank.sf2').match(Err(Decode(InvalidData(_)))));
		var stats = cache.stats();
		cache.dispose();
		Files.removeTree(directory).unwrap();
		if (answers.indexOf(false) >= 0 || stats.failedLoads != 2 || stats.banks != 0)
			throw new Exception("SoundFontCache.acquire answered " + answers + " with " + stats);
	}

	/** Leases share a bank across spellings of its path and across threads, and a held lease pins the budget. */
	static function verifySoundFontCache():Void {
		var fixture = "../../../vendor/nativekit/modules/audio/tests/fixtures/minimal.sf2";
		var directory = "build/soundfont-cache";
		Files.removeTree(directory).unwrap();
		Files.createDirectory(directory).unwrap();
		Files.copy(fixture, '$directory/other.sf2').unwrap();
		var cache = new SoundFontCache(1, 4096);
		var first = cache.acquire(fixture).unwrap();
		var again = cache.acquire("./" + fixture).unwrap();
		var pinned = cache.acquire('$directory/other.sf2').match(Err(Pinned));
		var presets = again.presets().length;
		first.dispose();
		again.dispose();
		cache.acquire('$directory/other.sf2').unwrap().dispose();
		var stats = cache.stats();
		cache.dispose();
		if (!pinned || presets != 1 || stats.loads != 2 || stats.hits != 1 || stats.evictions != 1 || stats.banks != 1)
			throw new Exception('SoundFontCache leases: pinned $pinned, presets $presets, $stats');

		cache = new SoundFontCache();
		var finished = new std.thread.Semaphore();
		var guard = new std.thread.Mutex();
		var leased = 0;
		for (_ in 0...4)
			std.thread.Thread.spawn("audio.smoke.lease", () -> {
				var outcome = cache.acquire(fixture);
				guard.acquire();
				switch outcome {
					case Ok(lease):
						leased++;
						lease.dispose();
					case Err(_):
				}
				guard.release();
				finished.release();
			});
		for (_ in 0...4)
			finished.acquire();
		stats = cache.stats();
		cache.dispose();
		Files.removeTree(directory).unwrap();
		if (leased != 4 || stats.loads != 1 || stats.hits != 3)
			throw new Exception('SoundFontCache across threads: $leased leased, $stats');
	}

	public static function checkMixer():Void {
		var init = new InitOptions();
		init.set_api_version(NativeKit.nk_api_version());
		var runtime = Runtime.startNative(init);
		var bus:Null<Bus> = null;
		var lowPass:Null<BusEffect> = null;
		var highPass:Null<BusEffect> = null;
		var delay:Null<BusEffect> = null;
		var parentBus:Null<Bus> = null;
		var baseSnapshot:Null<MixSnapshot> = null;
		var duckSnapshot:Null<MixSnapshot> = null;
		var clip:Null<Clip> = null;
		var cue:Null<AudioCue> = null;
		var cueVoice:Null<Voice> = null;
		var polyCue:Null<AudioCue> = null;
		var polyVoice:Null<Voice> = null;
		var emitter:Null<AudioEmitter> = null;
		var emitterVoice:Null<Voice> = null;
		var trackPlayer:Null<AudioTrackPlayer> = null;
		var first:Null<Voice> = null;
		var second:Null<Voice> = null;
		var completion:Null<Voice> = null;
		var transitionSubscription:Null<AudioEventSubscription> = null;
		var completionSubscription:Null<AudioEventSubscription> = null;
		var resourceCache:Null<ResourceCache> = null;
		var audioBank:Null<AudioBank> = null;
		var bankEntry:Null<AudioBankEntry> = null;
		var stolenTransition = false;
		var virtualizedTransition = false;
		var resumedTransition = false;
		try {
			var resource = new Resource("file:///nativekit-audio-smoke.wav", "audio/wav", "smoke.wav");
			if (resource.uri != "file:///nativekit-audio-smoke.wav" || resource.mimeType != "audio/wav"
				|| resource.displayName != "smoke.wav")
				throw new Exception("Haxe resource descriptor did not retain metadata");
			var nativeResource = resource.nativeValue();
			if (nativeResource.get_struct_size() != ResourceValue.byteSize()
				|| nativeResource.get_flags() != resource.flags
				|| nativeResource.get_uri() != resource.uri || nativeResource.get_mime_type() != resource.mimeType
				|| nativeResource.get_display_name() != resource.displayName)
				throw new Exception("Haxe resource descriptor did not build its ABI value");
			resourceCache = ResourceCache.create();
			audioBank = new AudioBank(resourceCache, runtime.events);
			var bankFailed = false;
			var bankFailure:Null<haxeon.platform.NativeKitError> = null;
			audioBank.onFailed = (entry, result) -> {
				if (entry.name == "missing-audio") {
					bankFailed = true;
					bankFailure = result;
				}
			};
			bankEntry = audioBank.loadAsync("missing-audio",
				new Resource("file:///nativekit-audio-bank-missing.wav", "audio/wav", "missing.wav"));
			if (!bankEntry.isLoading() && !bankEntry.isFailed())
				throw new Exception("Haxe audio bank returned an invalid load state");
			for (_ in 0...20) {
				if (bankFailed)
					break;
				NativeKit.nk_wait_events_timeout_checked(0.05);
				while (runtime.events.poll()) {}
			}
			if (!bankFailed || !bankEntry.isFailed() || bankFailure == null || bankEntry.loadError() == null)
				throw new Exception("Haxe audio bank did not deliver its async failure lifecycle");
			if (audioBank.find("missing-audio") != bankEntry || !audioBank.unload("missing-audio")
				|| audioBank.find("missing-audio") != null || audioBank.count() != 0)
				throw new Exception("Haxe audio bank did not unload its failed entry");
			bankEntry = null;
			audioBank.dispose();
			audioBank = null;
			resourceCache.dispose();
			resourceCache = null;
			var deviceCount = Mixer.deviceCount();
			if (deviceCount <= 0)
				throw new Exception("Haxe audio device enumeration returned no playback devices");
			if (Mixer.deviceName(0).length == 0)
				throw new Exception("Haxe audio device enumeration returned an empty device name");
			Mixer.deviceIsDefault(0);
			var deviceOptions = new DeviceOptions {sampleRate = 48000, channels = 2, noAutoStart = true};
			Mixer.configureDevice(deviceOptions).unwrap();
			if (Mixer.deviceState() != DeviceState.Uninitialized)
				throw new Exception("Haxe audio device did not remain uninitialized before start");
			Mixer.startDevice().unwrap();
			if (Mixer.deviceState() != DeviceState.Started)
				throw new Exception("Haxe audio device did not start");
			Mixer.stopDevice();
			if (Mixer.deviceState() != DeviceState.Stopped)
				throw new Exception("Haxe audio device did not stop");
			Mixer.restartDevice().unwrap();
			if (Mixer.deviceState() != DeviceState.Started)
				throw new Exception("Haxe audio device did not restart");
			if (Mixer.sampleRate() != 48000)
				throw new Exception("Haxe audio device configuration did not apply its sample rate");
			Mixer.setMasterVolume(0.75);
			if (Mixer.masterVolume() != 0.75)
				throw new Exception("Haxe audio master volume did not round-trip");
			Mixer.setListenerPosition(new Vector3(4.0, 2.0, -3.0));
			var listenerPosition = Mixer.listenerPosition();
			if (listenerPosition.x != 4.0 || listenerPosition.y != 2.0 || listenerPosition.z != -3.0)
				throw new Exception("Haxe audio listener position did not round-trip");
			Mixer.setListenerDirection(new Vector3(0.0, 0.0, -1.0));
			var listenerDirection = Mixer.listenerDirection();
			if (listenerDirection.x != 0.0 || listenerDirection.y != 0.0 || listenerDirection.z != -1.0)
				throw new Exception("Haxe audio listener direction did not round-trip");
			Mixer.setListenerVelocity(new Vector3(1.0, 0.0, 0.0));
			var listenerVelocity = Mixer.listenerVelocity();
			if (listenerVelocity.x != 1.0 || listenerVelocity.y != 0.0 || listenerVelocity.z != 0.0)
				throw new Exception("Haxe audio listener velocity did not round-trip");
			Mixer.setListenerWorldUp(new Vector3(0.0, 1.0, 0.0));
			var listenerWorldUp = Mixer.listenerWorldUp();
			if (listenerWorldUp.x != 0.0 || listenerWorldUp.y != 1.0 || listenerWorldUp.z != 0.0)
				throw new Exception("Haxe audio listener world up did not round-trip");
			Mixer.setListenerCone(new Cone(0.5, 1.5, 0.25));
			var listenerCone = Mixer.listenerCone();
			if (listenerCone.innerAngleRadians != 0.5 || listenerCone.outerAngleRadians != 1.5
				|| listenerCone.outerGain != 0.25)
				throw new Exception("Haxe audio listener cone did not round-trip");
			Mixer.setSpeedOfSound(340.0);
			if (Mixer.speedOfSound() != 340.0)
				throw new Exception("Haxe audio speed of sound did not round-trip");
			var sampleRate = Mixer.sampleRate();
			if (sampleRate <= 0)
				throw new Exception("Haxe audio sample rate was invalid");
			var nowFrames = Mixer.timeFrames();
			parentBus = Bus.create();
			bus = Bus.create(parentBus);
			if (!bus.hasParent())
				throw new Exception("Haxe audio bus did not retain its parent");
			bus.setParent(null);
			if (bus.hasParent())
				throw new Exception("Haxe audio bus did not detach from its parent");
			bus.setParent(parentBus);
			if (!bus.hasParent())
				throw new Exception("Haxe audio bus did not reattach to its parent");
			bus.setVolume(0.5);
			if (bus.volume() != 0.5)
				throw new Exception("Haxe audio bus volume did not round-trip");
			baseSnapshot = MixSnapshot.create();
			baseSnapshot.captureBus(bus);
			if (baseSnapshot.busCount() != 1)
				throw new Exception("Haxe audio mix snapshot did not capture its bus");
			duckSnapshot = MixSnapshot.create();
			duckSnapshot.setBus(bus, 0.1, true);
			duckSnapshot.apply(0);
			if ((bus.volume() - 0.1).abs() > 0.0001 || !bus.isMuted())
				throw new Exception("Haxe audio mix snapshot did not apply its duck target");
			baseSnapshot.apply(0);
			if (bus.volume() != 0.5 || bus.isMuted())
				throw new Exception("Haxe audio mix snapshot did not restore its base target");
			duckSnapshot.clear();
			if (duckSnapshot.busCount() != 0)
				throw new Exception("Haxe audio mix snapshot did not clear its targets");
			duckSnapshot.dispose();
			duckSnapshot = null;
			baseSnapshot.dispose();
			baseSnapshot = null;
			lowPass = bus.addLowPass(2000.0, 2);
			highPass = bus.addHighPass(100.0, 1);
			delay = bus.addDelay(64, 0.5);
			if (lowPass.type() != EffectType.LowPass || highPass.type() != EffectType.HighPass
				|| delay.type() != EffectType.Delay)
				throw new Exception("Haxe audio bus effect types did not round-trip");
			if (lowPass.position() != 0 || highPass.position() != 1 || delay.position() != 2)
				throw new Exception("Haxe audio bus effect positions did not round-trip");
			highPass.setPosition(0);
			delay.setPosition(1);
			if (highPass.position() != 0 || delay.position() != 1 || lowPass.position() != 2)
				throw new Exception("Haxe audio bus effect reorder did not round-trip");
			delay.setEnabled(false);
			if (delay.isEnabled())
				throw new Exception("Haxe audio bus effect bypass did not round-trip");
			delay.setEnabled(true);
			lowPass.setLowPass(4000.0, 4);
			var lowPassSettings = lowPass.lowPass();
			if (lowPassSettings.cutoffFrequencyHz != 4000.0 || lowPassSettings.order != 4)
				throw new Exception("Haxe audio low-pass settings did not round-trip");
			highPass.setHighPass(250.0, 2);
			var highPassSettings = highPass.highPass();
			if (highPassSettings.cutoffFrequencyHz != 250.0 || highPassSettings.order != 2)
				throw new Exception("Haxe audio high-pass settings did not round-trip");
			delay.setDelayWet(0.25);
			if (delay.delayWet() != 0.25)
				throw new Exception("Haxe audio delay wet gain did not round-trip");
			delay.setDelayDry(0.75);
			if (delay.delayDry() != 0.75)
				throw new Exception("Haxe audio delay dry gain did not round-trip");
			delay.setDelayDecay(0.5);
			if (delay.delayDecay() != 0.5)
				throw new Exception("Haxe audio delay decay did not round-trip");
			highPass.dispose();
			highPass = null;
			delay.dispose();
			delay = null;
			var returnBus = Bus.create();
			var send = bus.addSend(returnBus, 0.25);
			send.setVolume(0.5);
			if (send.volume() != 0.5)
				throw new Exception("Haxe audio send gain did not round-trip");
			returnBus.dispose();
			send.dispose(); // Native destruction of either endpoint invalidates the send.
			send.dispose();
			if (!send.isDisposed())
				throw new Exception("Haxe audio send did not dispose after its destination");
			if (Mixer.channels() == 2) {
				var stereoDelay = bus.addStereoDelay();
				stereoDelay.setDelayTempo(120.0, 0.5);
				stereoDelay.setParameter(EffectParameter.PingPong, 1.0);
				if (stereoDelay.type() != EffectType.StereoDelay || stereoDelay.parameter(EffectParameter.DelaySeconds)
					!= 0.25 || stereoDelay.parameter(EffectParameter.DelayBeats) != 0.5
					|| stereoDelay.parameter(EffectParameter.PingPong) != 1.0)
					throw new Exception("Haxe stereo delay tempo controls did not round-trip");
				stereoDelay.reset();
				stereoDelay.dispose();
				var reverb = bus.addReverb();
				reverb.setParameter(EffectParameter.Wet, 0.25);
				reverb.setParameter(EffectParameter.DecaySeconds, 0.6);
				if (reverb.type() != EffectType.Reverb || reverb.parameter(EffectParameter.Wet) != 0.25
					|| reverb.latencyFrames() != 0 || (reverb.tailFrames() - sampleRate * 0.6).abs() > 1)
					throw new Exception("Haxe reverb controls did not round-trip");
				reverb.reset();
				reverb.setEnabled(false);
				reverb.dispose();
			}
			var dynamics = bus.addDynamics();
			dynamics.setParameter(EffectParameter.ThresholdDb, -20.0);
			dynamics.setParameter(EffectParameter.Ratio, 4.0);
			if (dynamics.type() != EffectType.Dynamics || dynamics.parameter(EffectParameter.Ratio) != 4.0)
				throw new Exception("Haxe dynamics controls did not round-trip");
			dynamics.reset();
			dynamics.dispose();
			var liveOptions = new haxeon.audio.dsp.DspEngineOptions {
				sampleRate = sampleRate,
				channels = Mixer.channels()
			};
			var live = haxeon.audio.dsp.DspEngine.create(liveOptions);
			live.attachToDevice().unwrap();
			live.setBus(bus);
			live.setBus(null);
			live.dispose();
			bus.fade(Bus.CURRENT_VOLUME, 0.75, 1);
			bus.fadeAt(0.75, 0.5, 1,
				nowFrames + sampleRate);
			bus.scheduleStart(nowFrames + sampleRate * 5);
			bus.scheduleStop(nowFrames + sampleRate * 6);
			bus.clearSchedule();
			verifyPcmClips();
			verifyLoadErrors();
			verifySoundFontCache();
			clip = Clip.fromMemory(tinyWav()).unwrap();
			var options = new VoiceOptions();
			options.looping = true;
			first = clip.createVoice(options);
			second = clip.createVoice(options);
			first.setBus(bus);
			second.setBus(bus);
			completion = clip.createVoice(new VoiceOptions());
			completion.setBus(bus);
			if (first.nativeHandle().rawValue == second.nativeHandle().rawValue)
				throw new Exception("Haxe audio voices did not receive independent handles");
			if (!completion.isReady())
				throw new Exception("Haxe synchronous audio voice did not start ready");
			var concurrency = new BusConcurrencyOptions();
			concurrency.maxVoices = 1;
			bus.setConcurrency(concurrency);
			var queriedConcurrency = bus.concurrency();
			if (queriedConcurrency.maxVoices != 1 || queriedConcurrency.stealPolicy != VoiceStealPolicy.None
				|| queriedConcurrency.virtualize)
				throw new Exception("Haxe audio bus concurrency policy did not round-trip");
			first.setPriority(1);
			second.setPriority(2);
			first.start();
			var rejected = false;
			try {
				second.start();
			} catch (_:Exception) {
				rejected = true;
			}
			if (!rejected)
				throw new Exception("Haxe audio bus concurrency limit did not reject a voice");
			var firstHandle = first.nativeHandle(), secondHandle = second.nativeHandle();
			transitionSubscription = AudioEvents.listen(runtime.events, value -> {
				switch value {
					case VoiceStolen(source) if (source.rawValue == firstHandle.rawValue):
						stolenTransition = true;
					case VoiceVirtualized(source) if (source.rawValue == secondHandle.rawValue):
						virtualizedTransition = true;
					case VoiceResumed(source) if (source.rawValue == secondHandle.rawValue):
						resumedTransition = true;
					case _:
				}
			});
			first.stop();
			second.start();
			concurrency.stealPolicy = VoiceStealPolicy.LowestPriority;
			bus.setConcurrency(concurrency);
			second.stop();
			first.start();
			second.start();
			while (runtime.events.poll()) {}
			if (!stolenTransition)
				throw new Exception("Haxe audio voice stealing event was not delivered");
			if (first.isPlaying() || !second.isPlaying())
				throw new Exception("Haxe audio bus priority stealing did not select the lower-priority voice");
			concurrency.stealPolicy = VoiceStealPolicy.None;
			concurrency.virtualize = true;
			bus.setConcurrency(concurrency);
			second.stop();
			first.start();
			second.start();
			while (runtime.events.poll()) {}
			if (!virtualizedTransition)
				throw new Exception("Haxe audio voice virtualization event was not delivered");
			if (!second.isVirtualized() || !second.isPlaying())
				throw new Exception("Haxe audio voice virtualization did not activate");
			first.stop();
			while (runtime.events.poll()) {}
			if (!resumedTransition)
				throw new Exception("Haxe audio voice resume event was not delivered");
			if (second.isVirtualized() || !second.isPlaying())
				throw new Exception("Haxe audio virtualized voice did not resume");
			transitionSubscription.dispose();
			transitionSubscription = null;
			concurrency.maxVoices = 0;
			concurrency.virtualize = false;
			bus.setConcurrency(concurrency);
			second.stop();
			var cueOptions = new AudioCueOptions {
				maxVoices = 2,
				selection = haxeon.audio.Enums.AudioCueSelection.RoundRobin,
				volumeMin = 0.5,
				volumeMax = 0.5,
				pitchMin = 1.25,
				pitchMax = 1.25,
				priority = 1
			};
			cue = AudioCue.fromClips([clip, clip], runtime.events, bus, cueOptions);
			if (cue.variantCount() != 2 || cue.variant(0) != clip || cue.variant(1) != clip)
				throw new Exception("Haxe audio cue did not retain its clip variants");
			var playOverrides = new AudioPlayOptions {
				volume = 0.25,
				pitch = 1.5,
				priority = 3,
				position = new Vector3(1.0, 2.0, -3.0)
			};
			cueVoice = cue.play(playOverrides);
			if (cueVoice == null || cue.activeVoiceCount() != 1 || cue.voiceCount() != 1 || cue.variantIndex(cueVoice)
				!= 0 || cueVoice.volume() != 0.25 || cueVoice.pitch() != 1.5 || cueVoice.priority() != 3)
				throw new Exception("Haxe audio cue did not apply per-play overrides");
			var cuePosition = cueVoice.position();
			if (cuePosition.x != 1.0 || cuePosition.y != 2.0 || cuePosition.z != -3.0)
				throw new Exception("Haxe audio cue did not apply its per-play position");
			for (_ in 0...20) {
				if (cue.activeVoiceCount() == 0)
					break;
				NativeKit.nk_wait_events_timeout_checked(0.05);
				while (runtime.events.poll()) {}
			}
			if (cue.activeVoiceCount() != 0)
				throw new Exception("Haxe audio cue did not retire its completed voice");
			var reusedCueVoice = cue.play();
			if (reusedCueVoice == null || cue.variantIndex(reusedCueVoice) != 1 || cue.voiceCount() != 2
				|| reusedCueVoice.volume() != 0.5 || reusedCueVoice.pitch() != 1.25 || reusedCueVoice.priority() != 1)
				throw new Exception("Haxe audio cue did not select its next variant or range values");
			var nextCueVoice = cue.play();
			if (nextCueVoice == null || nextCueVoice != cueVoice || cue.variantIndex(nextCueVoice) != 0
				|| cue.voiceCount() != 2)
				throw new Exception("Haxe audio cue did not round-robin and reuse the matching variant pool");
			cue.stopAll();
			var polyOptions = new AudioCueOptions();
			polyOptions.maxVoices = 1;
			polyOptions.voiceOptions.looping = true;
			polyCue = AudioCue.fromClips([clip], runtime.events, bus, polyOptions);
			polyVoice = polyCue.play();
			if (polyVoice == null || polyCue.play() != null)
				throw new Exception("Haxe audio cue drop overflow policy did not cap polyphony");
			polyCue.overflow = haxeon.audio.Enums.AudioCueOverflow.StealOldest;
			var stolenCueVoice = polyCue.play();
			if (stolenCueVoice != polyVoice || polyCue.activeVoiceCount() != 1)
				throw new Exception("Haxe audio cue steal overflow policy did not recycle the oldest voice");
			polyCue.stopAll();
			polyCue.dispose();
			polyCue = null;
			polyVoice = null;
			emitter = new AudioEmitter(cue, runtime.events);
			emitter.setPosition(new Vector3(3.0, 4.0, -5.0));
			emitter.setDirection(new Vector3(0.0, 0.0, 1.0));
			emitter.setVelocity(new Vector3(0.5, 0.0, -0.25));
			emitterVoice = emitter.play();
			if (emitterVoice == null || emitter.activeVoiceCount() != 1)
				throw new Exception("Haxe audio emitter did not start a cue voice");
			var emitterPosition = emitterVoice.position();
			if (emitterPosition.x != 3.0 || emitterPosition.y != 4.0 || emitterPosition.z != -5.0)
				throw new Exception("Haxe audio emitter did not apply its position");
			if (!emitter.stop(emitterVoice) || emitter.activeVoiceCount() != 0)
				throw new Exception("Haxe audio emitter did not stop its voice");
			emitter.dispose();
			emitter = null;
			emitterVoice = null;
			var trackOptions = new AudioTrackOptions();
			trackOptions.voiceOptions.looping = true;
			trackOptions.volume = 0.8;
			var firstTrack = new AudioTrack(clip, trackOptions);
			trackOptions.volume = 0.6;
			var secondTrack = new AudioTrack(clip, trackOptions);
			trackOptions.voiceOptions.looping = false;
			var finiteTrack = new AudioTrack(clip, trackOptions);
			trackPlayer = new AudioTrackPlayer(runtime.events, bus);
			var trackStarted = 0;
			var trackEnded = 0;
			var transitionStarted = false;
			var transitionCompleted = false;
			var queuedTrackStarted = false;
			var firstTrackStarts = 0;
			var secondTrackStarts = 0;
			var finiteTrackStarts = 0;
			trackPlayer.onTrackEnded = _ -> {
				trackEnded++;
			};
			trackPlayer.onTransitionStarted = (from, to) -> {
				if (from == firstTrack && to == secondTrack)
					transitionStarted = true;
			};
			trackPlayer.onTransitionCompleted = track -> {
				if (track == secondTrack)
					transitionCompleted = true;
			};
			trackPlayer.onTrackStarted = track -> {
				trackStarted++;
				if (track == firstTrack) {
					firstTrackStarts++;
					queuedTrackStarted = true;
				} else if (track == secondTrack)
					secondTrackStarts++;
				else if (track == finiteTrack)
					finiteTrackStarts++;
			};
			var firstTrackVoice = trackPlayer.play(firstTrack);
			if (firstTrackVoice == null || trackPlayer.currentTrack() != firstTrack || trackStarted != 1)
				throw new Exception("Haxe audio track player did not start its current track");
			var transitionOptions = new AudioTransitionOptions {fadeInSeconds = 0.01, fadeOutSeconds = 0.01};
			var secondTrackVoice = trackPlayer.transitionTo(secondTrack, transitionOptions);
			if (secondTrackVoice == null || trackPlayer.currentTrack() != secondTrack || !trackPlayer.isTransitioning()
				|| !transitionStarted)
				throw new Exception("Haxe audio track player did not schedule its crossfade");
			for (_ in 0...20) {
				if (!trackPlayer.isTransitioning())
					break;
				NativeKit.nk_wait_events_timeout_checked(0.01);
				while (runtime.events.poll()) {}
				trackPlayer.update();
			}
			if (trackPlayer.isTransitioning() || trackPlayer.currentVoice() != secondTrackVoice || !transitionCompleted
				|| trackEnded != 1)
				throw new Exception("Haxe audio track player did not complete its shared-clock crossfade");
			queuedTrackStarted = false;
			trackPlayer.play(finiteTrack);
			trackPlayer.queue(firstTrack);
			if (trackPlayer.queuedTrack() != firstTrack)
				throw new Exception("Haxe audio track player did not retain its queued track");
			for (_ in 0...20) {
				if (trackPlayer.currentTrack() == firstTrack)
					break;
				NativeKit.nk_wait_events_timeout_checked(0.01);
				while (runtime.events.poll()) {}
				trackPlayer.update();
			}
			if (trackPlayer.currentTrack() != firstTrack)
				throw new Exception("Haxe audio track player current track did not advance after natural completion");
			if (trackPlayer.queuedTrack() != null)
				throw new Exception("Haxe audio track player did not clear its queued track after natural completion");
			if (trackStarted != 4)
				throw new Exception("Haxe audio track player started an unexpected number of tracks: " + trackStarted
					+ " first="
					+ firstTrackStarts + " second=" + secondTrackStarts + " finite=" + finiteTrackStarts);
			if (!queuedTrackStarted)
				throw new Exception("Haxe audio track player did not start its queued track after natural completion");
			trackPlayer.stop(0.01);
			if (!trackPlayer.isStopping())
				throw new Exception("Haxe audio track player did not schedule its fade-out");
			for (_ in 0...20) {
				if (trackPlayer.currentTrack() == null)
					break;
				NativeKit.nk_wait_events_timeout_checked(0.01);
				while (runtime.events.poll()) {}
				trackPlayer.update();
			}
			if (trackPlayer.currentTrack() != null || trackPlayer.isStopping() || trackEnded != 4)
				throw new Exception("Haxe audio track player did not complete its fade-out");
			trackPlayer.dispose();
			trackPlayer = null;
			cue.dispose();
			cue = null;
			cueVoice = null;
			clip.dispose();
			clip = null;
			if (!first.isLooping())
				throw new Exception("Haxe audio looping state did not round-trip");
			first.setVolume(0.5);
			if (first.volume() != 0.5)
				throw new Exception("Haxe audio volume did not round-trip");
			first.setSpatializationEnabled(true);
			if (!first.isSpatializationEnabled())
				throw new Exception("Haxe audio spatialization state did not round-trip");
			first.setPosition(new Vector3(8.0, -1.0, -6.0));
			var sourcePosition = first.position();
			if (sourcePosition.x != 8.0 || sourcePosition.y != -1.0 || sourcePosition.z != -6.0)
				throw new Exception("Haxe audio voice position did not round-trip");
			first.setDirection(new Vector3(0.0, 0.0, 1.0));
			var sourceDirection = first.direction();
			if (sourceDirection.x != 0.0 || sourceDirection.y != 0.0 || sourceDirection.z != 1.0)
				throw new Exception("Haxe audio voice direction did not round-trip");
			first.setVelocity(new Vector3(-2.0, 0.0, 0.5));
			var sourceVelocity = first.velocity();
			if (sourceVelocity.x != -2.0 || sourceVelocity.y != 0.0 || sourceVelocity.z != 0.5)
				throw new Exception("Haxe audio voice velocity did not round-trip");
			first.setAttenuationModel(AttenuationModel.Linear);
			if (first.attenuationModel() != AttenuationModel.Linear)
				throw new Exception("Haxe audio attenuation model did not round-trip");
			first.setPositioning(Positioning.Relative);
			if (first.positioning() != Positioning.Relative)
				throw new Exception("Haxe audio positioning did not round-trip");
			first.setRolloff(0.75);
			if (first.rolloff() != 0.75)
				throw new Exception("Haxe audio rolloff did not round-trip");
			first.setGainLimits(0.25, 0.75);
			var gainLimits:GainLimits = first.gainLimits();
			if (gainLimits.min != 0.25 || gainLimits.max != 0.75)
				throw new Exception("Haxe audio gain limits did not round-trip");
			first.setDistanceLimits(2.0, 100.0);
			var distanceLimits:DistanceLimits = first.distanceLimits();
			if (distanceLimits.min != 2.0 || distanceLimits.max != 100.0)
				throw new Exception("Haxe audio distance limits did not round-trip");
			first.setDopplerFactor(0.5);
			if (first.dopplerFactor() != 0.5)
				throw new Exception("Haxe audio Doppler factor did not round-trip");
			first.setCone(new Cone(0.25, 1.25, 0.25));
			var sourceCone = first.cone();
			if (sourceCone.innerAngleRadians != 0.25 || sourceCone.outerAngleRadians != 1.25
				|| sourceCone.outerGain != 0.25)
				throw new Exception("Haxe audio voice cone did not round-trip");
			first.setDirectionalAttenuationFactor(0.25);
			if (first.directionalAttenuationFactor() != 0.25)
				throw new Exception("Haxe audio directional attenuation did not round-trip");
			var fadeFrames = (sampleRate / 100).toInt();
			first.fade(Voice.CURRENT_VOLUME, 0.25, fadeFrames);
			first.fadeAt(0.25, 0.5, fadeFrames,
				nowFrames + sampleRate);
			first.scheduleStart(nowFrames);
			first.scheduleStop(nowFrames + sampleRate * 2);
			first.clearSchedule();
			first.start();
			second.start();
			completion.start();
			if (!bus.isPlaying())
				throw new Exception("Haxe audio bus did not observe playback");
			var completed = false;
			var completionHandle = completion.nativeHandle();
			completionSubscription = AudioEvents.listen(runtime.events, value -> {
				switch value {
					case VoiceComplete(source) if (source.rawValue == completionHandle.rawValue):
						completed = true;
					case _:
						completed = completed;
				}
			});
			for (_ in 0...20) {
				if (completed)
					break;
				NativeKit.nk_wait_events_timeout_checked(0.05);
				runtime.events.poll();
			}
			if (!completed)
				throw new Exception("Haxe audio voice completion event was not delivered");
			completionSubscription.dispose();
			completionSubscription = null;
			bus.setMuted(true);
			if (!bus.isMuted())
				throw new Exception("Haxe audio mute state did not round-trip");
			bus.setMuted(false);
			bus.stop();
			first.stop();
			second.stop();
			completion.stop();
			first.dispose();
			first = null;
			second.dispose();
			second = null;
			completion.dispose();
			completion = null;
			bus.dispose();
			bus = null;
			parentBus.dispose();
			parentBus = null;
			if (!lowPass.isDisposed())
				throw new Exception("Haxe audio bus did not release its child effect");
			lowPass = null;
		} catch (error:Exception) {
			if (transitionSubscription != null)
				transitionSubscription.dispose();
			if (completionSubscription != null)
				completionSubscription.dispose();
			if (first != null)
				first.dispose();
			if (second != null)
				second.dispose();
			if (completion != null)
				completion.dispose();
			if (polyCue != null)
				polyCue.dispose();
			if (emitter != null)
				emitter.dispose();
			if (trackPlayer != null)
				trackPlayer.dispose();
			if (audioBank != null)
				audioBank.dispose();
			if (resourceCache != null)
				resourceCache.dispose();
			if (cue != null)
				cue.dispose();
			if (lowPass != null)
				lowPass.dispose();
			if (highPass != null)
				highPass.dispose();
			if (delay != null)
				delay.dispose();
			if (duckSnapshot != null)
				duckSnapshot.dispose();
			if (baseSnapshot != null)
				baseSnapshot.dispose();
			if (clip != null)
				clip.dispose();
			if (bus != null)
				bus.dispose();
			if (parentBus != null)
				parentBus.dispose();
			runtime.dispose();
			throw error;
		}
		runtime.dispose();
	}
}

/** Audio argument errors are BindingErrors, which name the operation. */
@:test function argumentErrors():Void {
	var argument = false;
	try new haxeon.audio.dsp.DspRenderTarget(0, 2) catch (error:haxeon.platform.BindingError) {
		argument = error.kind == haxeon.platform.BindingErrorKind.InvalidArgument
			&& error.operation == "DspRenderTarget.new";
	}
	if (!argument)
		throw new Exception("Audio argument errors must use BindingError");
}

/**
 * Banks, devices, buses and their effects, snapshots, cues, emitters, tracks and voice stealing, on the default playback
 * device.
 */
@:test function mixer():Void
	MixerTests.checkMixer();
