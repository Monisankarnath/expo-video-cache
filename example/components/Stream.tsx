import React, { useEffect, useRef, useState, useMemo } from "react";
import {
  BackHandler,
  FlatList,
  LayoutChangeEvent,
  Platform,
  StyleSheet,
  View,
  ListViewToken,
  TouchableOpacity,
  Text,
} from "react-native";
import VideoItem from "./VideoItem";
import { convertUrl } from "../utils/videoCache";
import { testVideos } from "../utils/testVideos";

type Props = {
  /** How many upcoming videos to load while the current one plays. */
  preload: number;
  onBack: () => void;
};

export default function Stream({ preload, onBack }: Props) {
  const [listHeight, setListHeight] = useState(0);

  // 2. Dynamic Source Generation (The Fix 🛠️)
  // This runs ONLY when the component mounts. By this time, App.tsx
  // has already waited for startServer(), so the Native Module is ready.
  const videoSources = useMemo(() => {
    return testVideos.map((item) => ({
      // iOS: Use Proxy | Android: Use Native Cache
      uri: convertUrl(item.uri, Platform.OS === "ios"),
      useCaching: Platform.OS === "android",
    }));
  }, []);

  const [activeIndex, setActiveIndex] = useState(0);
  // The last video that may load. It only moves on once the current video has started, so that
  // on a slow connection upcoming videos don't take bandwidth the current one is waiting for.
  const [loadUpTo, setLoadUpTo] = useState(0);

  // Viewability Config for TikTok-style snapping
  const viewabilityConfigCallbackPairs = useRef([
    {
      viewabilityConfig: {
        itemVisiblePercentThreshold: 50,
      },
      onViewableItemsChanged: ({
        viewableItems,
      }: {
        viewableItems: ListViewToken[];
      }) => {
        const index = viewableItems[0]?.index;
        if (typeof index === "number") {
          setActiveIndex(index);
        }
      },
    },
  ]);

  // Android's back button returns to the start screen instead of closing the app.
  useEffect(() => {
    const subscription = BackHandler.addEventListener("hardwareBackPress", () => {
      onBack();
      return true;
    });
    return () => subscription.remove();
  }, [onBack]);

  const onLayout = (e: LayoutChangeEvent) => {
    const { height } = e.nativeEvent.layout;
    if (height > 0 && height !== listHeight) {
      setListHeight(height);
    }
  };

  return (
    <View style={styles.container} onLayout={onLayout}>
      {listHeight > 0 && (
        <FlatList
          data={videoSources}
          extraData={[activeIndex, loadUpTo]}
          style={styles.container}
          renderItem={({ item, index }) => {
            // Each VideoItem creates its player when it mounts, which starts loading the video.
            // Keep the previous one too, for swiping back.
            if (index < activeIndex - 1 || index > Math.max(activeIndex, loadUpTo)) {
              return <View style={{ height: listHeight }} />;
            }
            return (
              <VideoItem
                source={item}
                video={testVideos[index]}
                isActive={index === activeIndex}
                height={listHeight}
                onStart={() => setLoadUpTo(index + preload)}
              />
            );
          }}
          keyExtractor={(item) => item.uri}
          pagingEnabled
          removeClippedSubviews={Platform.OS === "ios"} // Safer to disable on Android if seeing black screens
          windowSize={5} // The current item plus 2 on each side, so that 2 can preload
          initialNumToRender={1}
          maxToRenderPerBatch={2}
          viewabilityConfigCallbackPairs={
            viewabilityConfigCallbackPairs.current
          }
          // Optimization: Pre-calculate layout to avoid jumps
          getItemLayout={(_data, index) => ({
            length: listHeight,
            offset: listHeight * index,
            index,
          })}
          showsVerticalScrollIndicator={false}
        />
      )}

      <TouchableOpacity style={styles.back} onPress={onBack}>
        <Text style={styles.backText}>Back</Text>
      </TouchableOpacity>
    </View>
  );
}

const styles = StyleSheet.create({
  container: {
    flex: 1,
    backgroundColor: "#000",
  },
  back: {
    position: "absolute",
    top: 70,
    left: 20,
    zIndex: 100,
    backgroundColor: "rgba(255, 255, 255, 0.8)",
    paddingHorizontal: 16,
    paddingVertical: 8,
    borderRadius: 20,
  },
  backText: {
    color: "#000",
    fontWeight: "bold",
    fontSize: 14,
  },
});
