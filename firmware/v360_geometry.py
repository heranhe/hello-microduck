"""Keep perception rays in physical camera axes after applying the Hello pixel transform."""


def apply(edit):
    main = 'mediad/src/main.rs'
    laser = 'mediad/src/laser.rs'
    edit(main, '''    if let Some(value) = &calibration {
        args.rotate = Some(value.rotation);
        args.flip_in_pipeline = true;
    }''', '''    if calibration.is_some() {
        args.flip_in_pipeline = true;
    }''')
    edit(main, '    let rotation = if args.flip_in_pipeline {',
         '''    let rotation = if let Some(c) = &calibration {
        mediad::pipeline::Rotation::from_degrees(c.rotation).expect("validated calibration")
    } else if args.flip_in_pipeline {''')
    start = '''            let _ = laser_hub.geometry.set(mediad::laser::Geometry::from_intrinsics(
                geometry,
                if args.flip_in_pipeline {
                    uyvy::Turn::None
                } else {
                    turn
                },
            ));'''
    edit(main, start, '''            let mut geometry = mediad::laser::Geometry::from_intrinsics(geometry, turn);
            if let Some(c) = &calibration {
                geometry = geometry.with_pixel_calibration(c.clone(), width, height);
            } else if args.flip_in_pipeline {
                let c = mediad::calibration::Calibration {
                    rotation: rotate, fine_degrees: 0.0,
                    mirror_horizontal: false, mirror_vertical: false,
                };
                geometry = geometry.with_pixel_calibration(c, width, height);
            }
            let _ = laser_hub.geometry.set(geometry);''')
    edit(main, '            rotate: frame_rotate,\n            intrinsics,',
         '            rotate: frame_rotate,\n            intrinsics: if args.flip_in_pipeline { None } else { intrinsics },')

    edit(laser, '    pub turn: Turn,', '''    pub turn: Turn,
    pub(crate) pixel_calibration: Option<(crate::calibration::Calibration, u32, u32, Turn)>,''')
    edit(laser, '            turn,\n        }', '            turn,\n            pixel_calibration: None,\n        }', 2)
    edit(laser, '                turn,\n            };', '                turn,\n                pixel_calibration: None,\n            };')
    edit('mediad/src/ball.rs', '            turn,\n        }',
         '            turn,\n            pixel_calibration: None,\n        }')
    edit(laser, '    /// The ray `[x, y]`', '''    pub fn with_pixel_calibration(
        mut self, calibration: crate::calibration::Calibration, width: u32, height: u32,
    ) -> Self {
        self.pixel_calibration = Some((calibration, width, height, self.turn));
        // Overlay and detector boxes already use the delivered orientation.
        self.turn = Turn::None;
        self
    }

    /// The ray `[x, y]`''')
    edit(laser, '''        let (x, y) = self.undistort''', '''        let (u, v, physical_turn) = match &self.pixel_calibration {
            Some((calibration, width, height, turn)) => {
                let [u, v] = calibration.sensor_pixel(u, v, *width, *height);
                (u, v, *turn)
            }
            None => (u, v, self.turn),
        };
        let (x, y) = self.undistort''')
    edit(laser, '        match self.turn {\n            Turn::None => [x, y],',
         '        match physical_turn {\n            Turn::None => [x, y],')

    edit('mediad/src/calibration.rs', '\n#[cfg(test)]', '''
impl Calibration {
    /// Undo the fine rotation, mirrors and quarter turn before using sensor intrinsics.
    pub(crate) fn sensor_pixel(&self, u: f64, v: f64, width: u32, height: u32) -> [f64; 2] {
        let (out_width, out_height) = self.output(width, height);
        // GStreamer's geometric rotate element uses width/2 and height/2 as its pivot.
        let (cx, cy) = (f64::from(out_width) / 2.0, f64::from(out_height) / 2.0);
        let (sin, cos) = self.fine_degrees.to_radians().sin_cos();
        let (x, y) = (u - cx, v - cy);
        let mut u = x * cos - y * sin + cx;
        let mut v = x * sin + y * cos + cy;
        if self.mirror_horizontal { u = f64::from(out_width - 1) - u; }
        if self.mirror_vertical { v = f64::from(out_height - 1) - v; }
        let (w, h) = (f64::from(width - 1), f64::from(height - 1));
        match self.rotation {
            90 => [v, h - u],
            180 => [w - u, h - v],
            270 => [w - v, u],
            _ => [u, v],
        }
    }
}

#[cfg(test)]''')
    edit(laser, '    fn geometry(turn: Turn) -> Geometry {', '''
    #[test]
    fn calibrated_pixels_and_sensor_pixels_give_the_same_physical_ray() {
        let native = geometry(Turn::Right);
        let calibrated = native.clone().with_pixel_calibration(crate::calibration::Calibration {
            rotation: 90, fine_degrees: 0.0, mirror_horizontal: true, mirror_vertical: false,
        }, 320, 240);
        assert_eq!(calibrated.ray(20.0, 260.0), native.ray(260.0, 20.0));
        assert_eq!(calibrated.upright_px(20.0, 260.0, 240, 320), [20.0, 260.0]);

        let fine = native.clone().with_pixel_calibration(crate::calibration::Calibration {
            rotation: 0, fine_degrees: 30.0, mirror_horizontal: false, mirror_vertical: false,
        }, 320, 240);
        let actual = fine.ray(180.0, 120.0);
        let expected = native.ray(160.0 + 10.0 * 3.0_f64.sqrt(), 130.0);
        for (a, b) in actual.into_iter().zip(expected) { assert!((a - b).abs() < 1e-10); }
    }

    fn geometry(turn: Turn) -> Geometry {''')
