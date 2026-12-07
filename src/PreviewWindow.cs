using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace ClipHelper
{
    /// <summary>图片大图预览：适应窗口显示、仅复制、直接粘贴。</summary>
    public class PreviewWindow : Window
    {
        Store _store;
        ClipItem _item;
        Action<ClipItem, bool> _act;

        Image _img;
        ScaleTransform _scale = new ScaleTransform(1, 1);
        TranslateTransform _pan = new TranslateTransform();
        TransformGroup _zoomGroup;
        double _zoomLevel = 1.0;
        bool _dragging;
        Point _dragStart;
        double _panStartX, _panStartY;
        TextBlock _zoomLabel;
        const double ZoomMin = 0.25;
        const double ZoomMax = 8.0;
        const double ZoomStep = 1.25;

        internal PreviewWindow(ClipItem it, Store store, AppSettings cfg, Action<ClipItem, bool> act)
        {
            _store = store;
            _item = it;
            _act = act;
            _zoomGroup = new TransformGroup();
            _zoomGroup.Children.Add(_scale);
            _zoomGroup.Children.Add(_pan);

            Ui.SetupWindow(this, true);
            // 高 DPI / 小屏幕下按工作区收缩，避免底部按钮行被屏幕边缘裁掉
            Rect wa = SystemParameters.WorkArea;
            Width = Math.Max(560, Math.Min(880, wa.Width - 32));
            Height = Math.Max(380, Math.Min(620, wa.Height - 32));
            ShowInTaskbar = false;
            Topmost = true;
            WindowStartupLocation = WindowStartupLocation.CenterScreen;

            Border card = new Border();
            card.Background = Theme.PanelSolid;
            card.BorderBrush = Theme.PanelBorder;
            card.BorderThickness = new Thickness(1);

            Grid root = new Grid();
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(44) });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(54) });

            // 头部（两列：标题占满可伸缩区，右侧依次是缩放控件与关闭按钮）
            Grid head = new Grid();
            head.Margin = new Thickness(16, 0, 10, 0);
            head.ColumnDefinitions.Add(new ColumnDefinition());
            ColumnDefinition headRight = new ColumnDefinition();
            headRight.Width = GridLength.Auto;
            head.ColumnDefinitions.Add(headRight);

            StackPanel left = new StackPanel();
            left.Orientation = Orientation.Horizontal;
            left.VerticalAlignment = VerticalAlignment.Center;
            Border badge = new Border();
            badge.Background = Theme.AccSoft;
            badge.CornerRadius = new CornerRadius(3);
            badge.Padding = new Thickness(6, 1, 6, 1);
            badge.Child = Ui.Text("图片", 10.5, Theme.Acc);
            badge.VerticalAlignment = VerticalAlignment.Center;
            badge.Margin = new Thickness(0, 0, 8, 0);
            left.Children.Add(badge);
            TextBlock title = Ui.Text("图片 " + it.Created.ToString("yyyy-MM-dd HHmmss") + ".png", 12, Theme.Txt2);
            title.VerticalAlignment = VerticalAlignment.Center;
            title.TextTrimming = TextTrimming.CharacterEllipsis;
            left.Children.Add(title);
            Grid.SetColumn(left, 0);
            head.Children.Add(left);

            StackPanel tools = new StackPanel();
            tools.Orientation = Orientation.Horizontal;
            tools.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(tools, 1);

            ClickBox zoomOut = Ui.IconBtn(Ui.Icon("M3,8 L13,8", 13, Theme.Txt2, 1.5), "缩小", delegate { ZoomBy(1 / ZoomStep); });
            zoomOut.VerticalAlignment = VerticalAlignment.Center;
            tools.Children.Add(zoomOut);

            _zoomLabel = Ui.Text("100%", 11, Theme.Txt2);
            _zoomLabel.VerticalAlignment = VerticalAlignment.Center;
            _zoomLabel.TextAlignment = TextAlignment.Center;
            _zoomLabel.MinWidth = 42;
            _zoomLabel.ToolTip = "点击恢复原始大小";
            _zoomLabel.MouseLeftButtonDown += delegate { ResetZoom(); };
            tools.Children.Add(_zoomLabel);

            ClickBox zoomIn = Ui.IconBtn(Ui.Icon("M3,8 L13,8 M8,3 L8,13", 13, Theme.Txt2, 1.5), "放大", delegate { ZoomBy(ZoomStep); });
            zoomIn.VerticalAlignment = VerticalAlignment.Center;
            tools.Children.Add(zoomIn);

            ClickBox fit = Ui.IconBtn(Ui.Icon("M3,6 L3,3 L6,3 M10,3 L13,3 L13,6 M13,10 L13,13 L10,13 M6,13 L3,13 L3,10", 13, Theme.Txt2, 1.5), "恢复原始大小", ResetZoom);
            fit.VerticalAlignment = VerticalAlignment.Center;
            tools.Children.Add(fit);

            ClickBox close = Ui.IconBtn(Ui.Icon("M4,4 L12,12 M12,4 L4,12", 13, Theme.Txt2, 1.5), "关闭", Close);
            close.VerticalAlignment = VerticalAlignment.Center;
            close.Margin = new Thickness(8, 0, 0, 0);
            tools.Children.Add(close);
            head.Children.Add(tools);
            Grid.SetRow(head, 0);
            root.Children.Add(head);

            Border lineTop = new Border();
            lineTop.Height = 1;
            lineTop.Background = Theme.Line;
            lineTop.VerticalAlignment = VerticalAlignment.Bottom;
            Grid.SetRow(lineTop, 0);
            root.Children.Add(lineTop);

            // 图片
            Border stage = new Border();
            stage.Background = Theme.IsLight ? Theme.Hex("#EEF1F5") : Theme.Hex("#0C0E12");
            stage.Margin = new Thickness(0);
            stage.ClipToBounds = true;
            stage.MouseWheel += delegate(object s, MouseWheelEventArgs e)
            {
                if (_img == null) return;
                ZoomBy(e.Delta > 0 ? ZoomStep : 1 / ZoomStep, e.GetPosition(this));
                e.Handled = true;
            };
            stage.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e)
            {
                if (_img == null || _zoomLevel <= 1.0 || e.ButtonState != MouseButtonState.Pressed) return;
                _dragging = true;
                _dragStart = e.GetPosition(stage);
                _panStartX = _pan.X;
                _panStartY = _pan.Y;
                stage.CaptureMouse();
                stage.Cursor = Cursors.Hand;
                e.Handled = true;
            };
            stage.MouseMove += delegate(object s, MouseEventArgs e)
            {
                if (!_dragging)
                {
                    stage.Cursor = _zoomLevel > 1.0 ? Cursors.Hand : Cursors.Arrow;
                    return;
                }
                Point cur = e.GetPosition(stage);
                _pan.X = _panStartX + (cur.X - _dragStart.X);
                _pan.Y = _panStartY + (cur.Y - _dragStart.Y);
            };
            stage.MouseLeftButtonUp += delegate(object s, MouseButtonEventArgs e)
            {
                if (!_dragging) return;
                _dragging = false;
                stage.ReleaseMouseCapture();
                stage.Cursor = _zoomLevel > 1.0 ? Cursors.Hand : Cursors.Arrow;
            };
            BitmapImage bmp = Store.LoadBitmap(store.ImagePath(it));
            if (bmp != null)
            {
                Image img = new Image();
                img.Source = bmp;
                img.Stretch = Stretch.Uniform;
                img.Margin = new Thickness(18);
                img.RenderTransformOrigin = new Point(0.5, 0.5);
                img.RenderTransform = _zoomGroup;
                RenderOptions.SetBitmapScalingMode(img, BitmapScalingMode.HighQuality);
                stage.Child = img;
                _img = img;
            }
            Grid.SetRow(stage, 1);
            root.Children.Add(stage);

            // 底部
            Grid foot = new Grid();
            foot.Margin = new Thickness(16, 0, 16, 0);
            foot.ColumnDefinitions.Add(new ColumnDefinition());
            ColumnDefinition footRight = new ColumnDefinition();
            footRight.Width = GridLength.Auto;
            foot.ColumnDefinitions.Add(footRight);
            Border lineBottom = new Border();
            lineBottom.Height = 1;
            lineBottom.Background = Theme.Line;
            lineBottom.VerticalAlignment = VerticalAlignment.Top;
            Grid.SetRow(lineBottom, 2);
            root.Children.Add(lineBottom);

            TextBlock meta = Ui.Text(it.W + " × " + it.H + " · " + TextUtil.SizeText(it.Bytes) + " · " + it.Fmt + " · 来自 " + it.App, 11, Theme.Txt3);
            meta.VerticalAlignment = VerticalAlignment.Center;
            meta.TextTrimming = TextTrimming.CharacterEllipsis;
            meta.Margin = new Thickness(0, 0, 14, 0);
            Grid.SetColumn(meta, 0);
            foot.Children.Add(meta);

            StackPanel btns = new StackPanel();
            btns.Orientation = Orientation.Horizontal;
            btns.VerticalAlignment = VerticalAlignment.Center;

            ClickBox del = Ui.Btn("删除", false, true, delegate
            {
                bool ok = Ui.Confirm(this, "删除这张图片？", "删除后可以点「撤销」在 3 秒内找回；超过时间就会从历史和磁盘里移除。", "删除", "取消");
                if (!ok) return;
                _store.DeleteItem(it);
                _store.DeleteFilesOnly(it);
                Close();
            });
            del.Margin = new Thickness(0, 0, 8, 0);
            btns.Children.Add(del);

            ClickBox copy = Ui.Btn("仅复制", false, delegate
            {
                _store.SetClipboard(it);
                if (_act != null) _act(it, false);
                Close();
            });
            copy.Margin = new Thickness(0, 0, 8, 0);
            btns.Children.Add(copy);

            ClickBox paste = Ui.Btn("粘贴到当前窗口", true, delegate
            {
                if (_act != null) _act(it, true);
                Close();
            });
            btns.Children.Add(paste);

            foot.Children.Add(btns);
            Grid.SetColumn(btns, 1);
            Grid.SetRow(foot, 2);
            root.Children.Add(foot);

            card.Child = root;
            Content = card;
            Ui.EnableDrag(this, card, 44, _zoomLabel);

            PreviewKeyDown += delegate(object s, KeyEventArgs e)
            {
                if (e.Key == Key.Escape) Close();
            };
            Loaded += delegate
            {
                IntPtr hwnd = new WindowInteropHelper(this).Handle;
                Native.RoundCorners(hwnd);
                Activate();
            };
        }

        void ZoomBy(double factor, Point? mouse = null)
        {
            double next = Math.Max(ZoomMin, Math.Min(ZoomMax, _zoomLevel * factor));
            if (Math.Abs(next - _zoomLevel) < 0.0001) return;
            if (mouse.HasValue && _img != null)
            {
                // 缩放时补偿平移：让鼠标相对图片中心的偏移按比例收缩，鼠标下的像素原地不动
                Point center = _img.TransformToVisual(this).Transform(new Point(_img.ActualWidth / 2, _img.ActualHeight / 2));
                double ratio = 1.0 - next / _zoomLevel;
                _pan.X += (mouse.Value.X - center.X) * ratio;
                _pan.Y += (mouse.Value.Y - center.Y) * ratio;
            }
            _zoomLevel = next;
            _scale.ScaleX = _scale.ScaleY = next;
            UpdateZoomLabel();
        }

        void ResetZoom()
        {
            _zoomLevel = 1.0;
            _scale.ScaleX = _scale.ScaleY = 1.0;
            _pan.X = _pan.Y = 0;
            _dragging = false;
            UpdateZoomLabel();
        }

        void UpdateZoomLabel()
        {
            if (_zoomLabel != null) _zoomLabel.Text = Math.Round(_zoomLevel * 100) + "%";
        }

        public static void Open(ClipItem it, Store store, AppSettings cfg, Action<ClipItem, bool> act)
        {
            PreviewWindow w = new PreviewWindow(it, store, cfg, act);
            w.Show();
        }
    }
}
