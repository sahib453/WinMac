            BOOL rescue = enabled && want_fg && layer.first && !layer.second;
            assert(layer.calls == (want_fg ? 2 : 1));
            assert(args.waited_ns == 32);
            assert(drawable == (want_fg && !rescue ? layer.second : layer.first));
            assert(drawable_interp == (want_fg && !rescue ? layer.first : nil));
        }
    }
}
