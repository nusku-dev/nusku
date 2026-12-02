import DefaultTheme from "vitepress/theme";
import type { Theme } from "vitepress";
import CollectionList from "./CollectionList.vue";
import Landing from "./Landing.vue";
import "./style.css";

export default {
  extends: DefaultTheme,
  enhanceApp({ app }) {
    app.component("CollectionList", CollectionList);
    app.component("Landing", Landing);
  },
} satisfies Theme;
