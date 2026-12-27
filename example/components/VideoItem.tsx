import { useEvent } from "expo";
import { useVideoPlayer, VideoSource, VideoView } from "expo-video";
import React, { useEffect, useState, useRef } from "react";
import { Pressable, StyleSheet, Text, useWindowDimensions, View } from "react-native";
import NetInfo from "@react-native-community/netinfo";
import type { TestVideo } from "../utils/testVideos";

// How much of an upcoming video to load. Enough to start instantly without using much data.
const PRELOAD_SECONDS = 5;

type Props = {
  source: VideoSource;
  video: TestVideo;
  isActive: boolean;
  height: number;
  /** Called when the active video starts playing. */
  onStart: () => void;
};

export default function VideoItem({ source, video, isActive, height, onStart }: Props) {
  const [isMuted, setIsMuted] = useState(true);
  const { width } = useWindowDimensions();
  const wasOfflineRef = useRef(false);
  const isActiveRef = useRef(isActive);

  // Creating the player starts loading the video, even while it is paused.
  const player = useVideoPlayer(source, (player) => {
    player.loop = true;
    player.muted = isMuted;
    player.bufferOptions = { preferredForwardBufferDuration: PRELOAD_SECONDS };
  });

  useEffect(() => {
    isActiveRef.current = isActive;
    // 0 lets the player decide how much to buffer while it is being watched.
    player.bufferOptions = {
      preferredForwardBufferDuration: isActive ? 0 : PRELOAD_SECONDS,
    };
    if (isActive) {
      player.play();
    } else {
      player.pause();
    }
  }, [isActive, player]);

  const { status, error } = useEvent(player, "statusChange", {
    status: player.status,
  });

  const { isPlaying } = useEvent(player, "playingChange", {
    isPlaying: player.playing,
  });
  useEffect(() => {
    if (isActive && isPlaying) onStart();
  }, [isActive, isPlaying]);

  useEffect(() => {
    player.muted = isMuted;
  }, [isMuted, player]);
  useEffect(() => {
    const unsubscribe = NetInfo.addEventListener((state) => {
      const isConnected = state.isConnected ?? true;
      if (wasOfflineRef.current && isConnected) {
        player.replace(source);
        if (isActiveRef.current) {
          player.play();
        }
      }
      wasOfflineRef.current = !isConnected;
    });
    return () => unsubscribe();
  }, [player, source]);

  return (
    <Pressable
      onPress={() => setIsMuted((m) => !m)}
      style={[styles.container, { height, width }]}
    >
      <VideoView 
        style={styles.video} 
        player={player} 
        nativeControls={false}
      />
      <View style={styles.info} pointerEvents="none">
        <Text style={styles.title}>{video.title}</Text>
        <Text style={styles.detail}>{video.format}</Text>
        <Text style={styles.detail}>
          {error ? `error: ${error.message}` : status}
        </Text>
      </View>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  container: {
    flex: 1,
    backgroundColor: "#000",
  },
  video: {
    flex: 1,
  },
  info: {
    position: "absolute",
    left: 20,
    right: 20,
    bottom: 60,
  },
  title: {
    color: "#fff",
    fontSize: 18,
    fontWeight: "bold",
  },
  detail: {
    color: "#ccc",
    fontSize: 14,
    marginTop: 4,
  },
});