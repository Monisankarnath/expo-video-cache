import { useEvent } from "expo";
import { useVideoPlayer, VideoSource, VideoView } from "expo-video";
import React, { useEffect, useState, useRef } from "react";
import { Pressable, StyleSheet, Text, useWindowDimensions, View } from "react-native";
import NetInfo from "@react-native-community/netinfo";
import type { TestVideo } from "../utils/testVideos";

type Props = {
  source: VideoSource;
  video: TestVideo;
  isActive: boolean;
  height: number;
};

export default function VideoItem({ source, video, isActive, height }: Props) {
  const [isMuted, setIsMuted] = useState(true);
  const { width } = useWindowDimensions();
  const wasOfflineRef = useRef(false);
  const isActiveRef = useRef(isActive);
  useEffect(() => {
    isActiveRef.current = isActive;
    if (isActive) {
      player.play();
    } else {
      player.pause();
    }
  }, [isActive]);

  const player = useVideoPlayer(source, (player) => {
    player.loop = true;
    player.muted = isMuted;
  });
  const { status, error } = useEvent(player, "statusChange", {
    status: player.status,
  });

  // Report how each video did when it is scrolled away.
  useEffect(() => {
    if (!isActive) return;
    const startedAt = Date.now();
    return () => {
      const watched = ((Date.now() - startedAt) / 1000).toFixed(1);
      console.log(
        `[video] ${video.title} (${video.format}): ${player.status}, played ${player.currentTime.toFixed(1)}s in ${watched}s`,
      );
    };
  }, [isActive, player, video]);

  useEffect(() => {
    player.muted = isMuted;
  }, [isMuted, player]);
  useEffect(() => {
    const unsubscribe = NetInfo.addEventListener((state) => {
      const isConnected = state.isConnected ?? true;
      if (wasOfflineRef.current && isConnected) {
        console.log("🛜 Connection restored, reloading player...");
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